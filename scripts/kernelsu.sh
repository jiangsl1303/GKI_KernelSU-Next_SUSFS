#!/usr/bin/env bash
# Install KernelSU-Next (dev branch, which ships SUSFS 2.3.x) into the tree.
#
# KernelSU-Next's kernel/setup.sh:
#   * detects GKI 2.0 layout ($ROOT/common/drivers) vs classic ($ROOT/drivers),
#   * clones https://github.com/KernelSU-Next/KernelSU-Next into $ROOT,
#   * checks out its latest tag when given no ref, so we always pass one,
#   * symlinks drivers/kernelsu -> KernelSU-Next/kernel,
#   * inserts `source "drivers/kernelsu/Kconfig"` before endmenu.
#
# The critical safety property, same as upstream: setup.sh ends its checkout
# with `git checkout "$1" || echo "[-] Checkout default branch"`, so an invalid
# ref does NOT fail the script. We validate the ref first and verify the
# checkout afterwards.
#
# SUSFS pinning (KSU_SUSFS_MODE), the analogue of the OnePlus repo's auto-pin:
#   latest -- ref `dev` = newest commit. If its kernel/susfs/ does not compile
#             against this tree, walk backwards until one does
#             (scripts/pick_susfs_commit.py). Default, needs an out/ tree;
#             when it is not available yet this degrades to "use dev as-is"
#             and the LKM step reports the mismatch instead of dying.
#   compat -- always walk backwards (same solver, forced), for a kernel tree
#             that is known to trail dev.
#   pin    -- use KSU_REF verbatim, no probing at all.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# susfs.sh provides susfs_extra_cflags(); sourcing it is safe because it only
# builds anything when executed directly.
# shellcheck source=scripts/susfs.sh
. "$(dirname "${BASH_SOURCE[0]}")/susfs.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must point at the kernel source tree}
KSU_TREE_DIR="${KERNEL_DIR}/KernelSU-Next"
OUT_DIR="${KERNEL_DIR}/out"

KSU_REPO=https://github.com/KernelSU-Next/KernelSU-Next

# Which ref carries the SUSFS 2.3 LKM: dev (modern, >= 5.10) or legacy (< 5.10).
ksu_ref_for_version() {
	local requested=${1:-} kver
	kver=$(kernel_version "$KERNEL_DIR" || echo "5.10")
	if [ -z "$requested" ]; then
		if ver_ge "$kver" "5.10"; then
			echo dev
		else
			echo legacy
		fi
	else
		echo "$requested"
	fi
}

# hook mode: KernelSU-Next dev Kconfig depends on KPROBES && EXT4_FS; its
# hooking is kprobes-based on modern trees and patch-based on pre-GKI trees.
ksu_resolve_hook_mode() {
	local mode=${1:-auto} kver=$2
	if [ "$mode" = "auto" ]; then
		if ver_ge "$kver" "5.10"; then
			mode="kprobes"
		else
			mode="manual"
		fi
		info "hook mode 'auto' resolved to '${mode}' for kernel ${kver}"
	fi
	export_env KSU_HOOK_MODE_RESOLVED "$mode"
}

# pin_susfs -- decide which KernelSU-Next commit this build gets.
#
# Runs *after* setup.sh and after the defconfig, so out/ may already hold a
# usable .config: then the newest commit that actually compiles kernel/susfs
# wins. Called with no out/ tree (e.g. a bare manual run) it leaves the
# checkout on `dev` and says so.
pin_susfs() {
	local mode=${KSU_SUSFS_MODE:-latest}
	local ref_resolved=${1:-dev}
	local solver
	solver="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pick_susfs_commit.py"

	if [ "$mode" = "pin" ]; then
		info "SUSFS mode 'pin': using ${ref_resolved} as-is"
		export_env SUSFS_PIN_SOURCE "manual"
		return 0
	fi

	# The probe must compile with the same flags the real LKM build uses,
	# otherwise it validates a command line that never runs. susfs.sh owns
	# those flags; it is sourced at the top of this file.
	local flags
	# Recompute from the current checkout. A previous pin invocation may have
	# exported this generated value through GITHUB_ENV; feeding it back into
	# susfs_extra_cflags would duplicate every include flag.
	unset KSU_EXTRA_CFLAGS || true
	if flags=$(susfs_extra_cflags "$KSU_TREE_DIR" 2>/dev/null) && [ -n "$flags" ]; then
		export_env KSU_EXTRA_CFLAGS "$flags"
		info "probe reuses the LKM build flags: ${flags}"
	else
		warn "susfs_extra_cflags unavailable; probing with the default include set"
	fi

	if [ ! -f "$solver" ]; then
		warn "SUSFS solver missing at ${solver}; keeping ${ref_resolved}"
		export_env SUSFS_PIN_SOURCE "missing-solver"
		return 0
	fi
	if [ ! -f "${OUT_DIR:-${KERNEL_DIR}/out}/.config" ]; then
		warn "no out/.config yet; keeping ${ref_resolved} unverified (the LKM step will report any breakage)"
		# Diagnose instead of guessing: this branch fired on the very run that
		# introduced the separate defconfig step, which was supposed to have
		# created exactly this file.
		local outd=${OUT_DIR:-${KERNEL_DIR}/out}
		warn "  OUT_DIR=${outd} exists=$([ -d "$outd" ] && echo yes || echo no) entries=$(ls -1 "$outd" 2>/dev/null | head -8 | tr '\n' ' ')"
		warn "  source .config: $([ -f "${KERNEL_DIR}/.config" ] && echo present || echo absent)"
		warn "  KERNEL_DIR=${KERNEL_DIR}"
		export_env SUSFS_PIN_SOURCE "unverified"
		return 0
	fi

	group "Pinning latest compatible SUSFS (mode: ${mode})"
	local json tries
	json="${WORKSPACE}/susfs-pick.json"
	tries=${SUSFS_MAX_TRIES:-6}
	rm -f "$json"

	if python3 "$solver" \
		--ksu-dir "$KSU_TREE_DIR" \
		--kernel-dir "$KERNEL_DIR" \
		--out "${OUT_DIR:-${KERNEL_DIR}/out}" \
		--target-ref "$ref_resolved" \
		--max-tries "$tries" \
		--cc "${CLANG_PATH:?CLANG_PATH must be set}/bin/clang" \
		--hostcflags "${HOSTCFLAGS:--Wno-error}" \
		--extra-cflags "${KSU_EXTRA_CFLAGS:-}" \
		--out-json "$json"; then
		local sha abi lkm
		sha=$(python3 -c "import json;d=json.load(open('$json'));print(d['sha'])")
		abi=$(python3 -c "import json;d=json.load(open('$json'));print(d.get('abi','') or '')")
		lkm=$(python3 -c "import json;d=json.load(open('$json'));print(d.get('lkm','') or '')")
		export_env KSU_COMMIT "$sha"
		export_env SUSFS_PIN_SOURCE "$( [ "$sha" = "$(git -C "$KSU_TREE_DIR" rev-parse "$ref_resolved")" ] && echo newest || echo walked-back )"
		export_env SUSFS_VERSION "${abi:-$lkm}"
		export_env SUSFS_LKM_VERSION "$lkm"
		# The pin replaces the whole checkout (git checkout --detach), so the
		# tree we glued into the kernel a moment ago is gone: the symlink is
		# still correct, but the Kbuild pin and the drivers/Makefile rule belong
		# to the *new* files. Re-apply them here, otherwise the commit we just
		# proved compilable is built with the previous commit's Kbuild.
		glue_ksu_tree "$KSU_TREE_DIR" || warn "could not re-apply the KSU build glue after pinning"
		ok "SUSFS pinned to ${sha:0:10} (abi ${abi:-?}, lkm ${lkm:-?}), source: ${SUSFS_PIN_SOURCE}"
		summary "| SUSFS pin | \`${sha:0:10}\` (${SUSFS_PIN_SOURCE}) |"
	else
		local rc=$?
		if [ "$rc" -eq 1 ]; then
			# Mode 'compat' exists precisely so a known-incompatible dev tip
			# does not get "kept": there is nothing compatible to keep. Leave
			# the rest of the artifacts intact and skip only the LKM.
			warn "no KernelSU-Next commit in the last ${tries} compiled kernel/susfs against this tree"
			export_env SUSFS_PIN_SOURCE "none-compatible"
			if [ "$mode" = "compat" ]; then
				warn "mode 'compat' asks for a compiling commit only: disabling the SUSFS LKM for this build"
				export_env ENABLE_SUSFS "false"
			fi
		else
			warn "SUSFS solver hit an infrastructure problem (rc=${rc}); keeping ${ref_resolved}"
			export_env SUSFS_PIN_SOURCE "solver-error"
		fi
	fi
	endgroup
}

# glue_ksu_tree <ksu_dir> -- make an arbitrary KSN checkout buildable inside
# this kernel tree: drivers/Makefile rule, drivers/Kconfig hook, and the
# absolute KSU_KERNEL_DIR + include dirs that a relative srctree breaks.
#
# Split out of install_ksun() because the SUSFS pin swaps the checkout *after*
# the install ran; the pinned commit carries its own, unpatched Kbuild.
glue_ksu_tree() {
	local ksu_dir=${1:?ksu dir required}
	local dirmake kconfig ksu_kbuild

	[ -d "$ksu_dir" ] || { warn "glue: ${ksu_dir} does not exist"; return 1; }

	if [ -d "$KERNEL_DIR/common/drivers" ]; then
		dirmake="$KERNEL_DIR/common/drivers/Makefile"
		kconfig="$KERNEL_DIR/common/drivers/Kconfig"
	else
		dirmake="$KERNEL_DIR/drivers/Makefile"
		kconfig="$KERNEL_DIR/drivers/Kconfig"
	fi

	# setup.sh only wires the Kconfig; the Makefile hook is NOT guaranteed.
	if ! grep -qE '^[[:space:]]*obj-\$\(CONFIG_KSU\)[[:space:]]*\+=[[:space:]]*kernelsu/?[[:space:]]*$' "$dirmake"; then
		if grep -qE '^[[:space:]]*obj-\$\(CONFIG_[A-Z0-9_]+\)[[:space:]]*\+=[[:space:]]*kernelsu/?[[:space:]]*$' "$dirmake"; then
			sed -i -E 's@^[[:space:]]*obj-\$\(CONFIG_[A-Z0-9_]+\)[[:space:]]*\+=[[:space:]]*kernelsu/?[[:space:]]*$@obj-$(CONFIG_KSU) += kernelsu/@' "$dirmake"
			warn "normalized stale drivers/Makefile KernelSU guard to CONFIG_KSU"
		else
			printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >>"$dirmake"
			warn "added missing CONFIG_KSU rule to drivers/Makefile"
		fi
	fi

	grep -q 'drivers/kernelsu/Kconfig' "$kconfig" \
		|| die "drivers/Kconfig was not wired up for kernelsu"

	# --- pin KSU source paths against relative-srctree kbuild -----------------
	# Two separate breakages, both from resolving paths through the
	# drivers/kernelsu symlink with a *relative* srctree (6.12 keeps srctree
	# relative inside sub-makes, older trees make it absolute):
	#
	#   a) `#include "uapi/app_profile.h"` -> not found, because
	#      kernel/include/uapi is itself a relative symlink to ../../uapi and
	#      the lexical `..` lands on KernelSU-Next/kernel/uapi.
	#   b) the preinit rule's prerequisite $(KSU_KERNEL_DIR)/preinit/runner/
	#      runner.c expands to ../../drivers/kernelsu/... , which from the
	#      object directory points into out/ and has no rule:
	#      "No rule to make target '../../drivers/kernelsu/preinit/runner/runner.c'"
	#
	# Pinning KSU_KERNEL_DIR to the real absolute source directory fixes both
	# upstream of the flags, and adding the concrete include dirs covers (a)
	# even if the pin is ever reverted. Both steps are idempotent.
	ksu_kbuild="$ksu_dir/kernel/Kbuild"
	if [ -f "$ksu_kbuild" ]; then
		sed -i -E "s@^KSU_KERNEL_DIR := .*@KSU_KERNEL_DIR := ${ksu_dir}/kernel@" "$ksu_kbuild"
		grep -q 'KSU_KERNEL_DIR := ' "$ksu_kbuild" \
			|| die "could not pin KSU_KERNEL_DIR in ${ksu_kbuild}"
		if ! grep -q 'KSU_EXTRA_INC' "$ksu_kbuild"; then
			{
				printf '\n# KSU_EXTRA_INC: concrete include dirs appended by the build script\n'
				printf 'ccflags-y += -I%s -I%s/kernel -I%s/kernel/include\n' \
					"$ksu_dir" "$ksu_dir" "$ksu_dir"
			} >>"$ksu_kbuild"
		fi
		info "pinned KSU_KERNEL_DIR and include dirs in $(basename "$ksu_kbuild")"
	fi
	return 0
}

# Resolve the KernelSU-Next ref this kernel should get.
ksu_ref_default() {
	ksu_ref_for_version "${KSU_REF:-}"
}

# refresh_ksu_facts <ksu_dir> [ref] -- re-read everything derived from the
# checkout: HEAD, SUSFS versions, and the labels that end up in the artifact
# name. Called at the end of the install and again after a pin moved HEAD.
refresh_ksu_facts() {
	local ksu_dir=${1:?ksu dir required}
	local ref=${2:-${KSU_REF_RESOLVED:-dev}}
	local head_sha head_desc susfs_ver lkm_ver f

	head_sha=$(git -C "$ksu_dir" rev-parse --short HEAD)
	head_desc=$(git -C "$ksu_dir" describe --tags --always 2>/dev/null || echo "$head_sha")
	export_env KSU_COMMIT "$(git -C "$ksu_dir" rev-parse HEAD)"

	# SUSFS version, located rather than assumed: KSN dev moved the LKM
	# version out of susfs.h into susfs_core.h (and the ABI/version string
	# lives in susfs_abi.h), so parsing one fixed path silently yielded "".
	# Report both numbers: the LKM version is what `ksud insmod` prints, the
	# SUSFS_VERSION_STR is what the manager shows.
	lkm_ver=""
	for f in "${ksu_dir}/kernel/susfs/susfs_core.h" "${ksu_dir}/kernel/susfs/susfs.h"; do
		[ -f "$f" ] || continue
		lkm_ver=$(sed -nE 's/^#define[[:space:]]+SUSFS_LKM_VERSION[[:space:]]+"([^"]+)".*/\1/p' "$f" | head -n1)
		[ -n "$lkm_ver" ] && break
	done
	susfs_ver=""
	for f in "${ksu_dir}/kernel/susfs/susfs_abi.h" "${ksu_dir}/kernel/susfs/susfs.h"; do
		[ -f "$f" ] || continue
		susfs_ver=$(sed -nE 's/^#define[[:space:]]+SUSFS_VERSION_STR[[:space:]]+"([^"]+)".*/\1/p' "$f" | head -n1)
		[ -n "$susfs_ver" ] && break
	done
	export_env SUSFS_LKM_VERSION "$lkm_ver"
	export_env SUSFS_VERSION "${susfs_ver:-$lkm_ver}"
	# Artifact name answers "which KSN, which SUSFS" without opening the zip:
	#   AnyKernel3-GKI-KSUN-SUSFS-KernelSU-Next_dev-448405a1-SUSFS-v2.4.0-android16-6.12-<time>
	export_env KSU_VERSION_LABEL "${ref}-${head_sha}"
	export_env UPLOADNAME "-KernelSU-Next_${ref}-${head_sha}-SUSFS-${SUSFS_VERSION:-unknown}"
	info "KernelSU-Next now at ${head_desc} (${head_sha}), SUSFS ${SUSFS_VERSION:-unknown} / LKM ${lkm_ver:-unknown}"
}

install_ksun() {
	local ref
	ref=$(ksu_ref_default)

	group "Installing KernelSU-Next"
	info "repository: ${KSU_REPO}"
	info "ref: ${ref}"

	ref_exists "$KSU_REPO" "$ref" \
		|| die "ref '${ref}' does not exist in ${KSU_REPO}.
       setup.sh would silently fall back to the latest tag and you would
       lose the SUSFS 2.3 code that lives on the dev branch.
       Available branches: $(git ls-remote --heads "$KSU_REPO" 2>/dev/null | awk '{print $2}' | sed 's@refs/heads/@@' | grep -v dependabot | tr '\n' ' ')"

	local setup_url="https://raw.githubusercontent.com/KernelSU-Next/KernelSU-Next/${ref}/kernel/setup.sh"
	info "running ${setup_url}"
	(
		cd "$KERNEL_DIR"
		fetch_stdout "$setup_url" | bash -s "$ref"
	) || die "KernelSU-Next setup.sh failed"

	# --- verify the installer did what it claims ---------------------------
	local ksu_dir
	ksu_dir="$KERNEL_DIR/KernelSU-Next"
	[ -d "$ksu_dir" ] || die "setup.sh finished but KernelSU-Next/ is missing"

	# Confirm we landed on the ref we asked for (silent-fallback check).
	local head_desc head_sha want
	head_sha=$(git -C "$ksu_dir" rev-parse --short HEAD)
	head_desc=$(git -C "$ksu_dir" describe --tags --always 2>/dev/null || echo "$head_sha")
	want=$(git -C "$ksu_dir" rev-parse --verify --quiet "${ref}^{commit}" 2>/dev/null || true)
	[ -n "$want" ] || die "could not resolve ${ref}^{commit} in ${ksu_dir}"
	[ "$want" = "$(git -C "$ksu_dir" rev-parse HEAD)" ] \
		|| die "KernelSU-Next is checked out at ${head_desc}, not the requested ref '${ref}'"

	glue_ksu_tree "$ksu_dir"
	ok "KernelSU-Next installed at ${head_desc} (${head_sha})"

	# Publish the installed ref now; the separate `pin` step runs only after
	# build.sh has generated out/.config and refreshes these facts if it moves
	# the checkout backwards.
	export_env KSU_REF_RESOLVED "$ref"
	export_env KSU_NAME "KernelSU-Next"
	export_env KSU_DIR "$KERNEL_DIR/KernelSU-Next"
	ksu_resolve_hook_mode "${KSU_HOOK_MODE:-auto}" "$(kernel_version "$KERNEL_DIR")"

	# --- publish facts later steps need ------------------------------------
	head_sha=$(git -C "$ksu_dir" rev-parse --short HEAD)
	head_desc=$(git -C "$ksu_dir" describe --tags --always 2>/dev/null || echo "$head_sha")
	export_env KSU_COMMIT "$(git -C "$ksu_dir" rev-parse HEAD)"

	refresh_ksu_facts "$ksu_dir" "$ref"

	summary "| KernelSU | \`KernelSU-Next\` @ \`${head_desc}\` (\`${KSU_COMMIT}\`) |"
	summary "| SUSFS | \`${SUSFS_VERSION:-n/a}\` (built-in LKM) |"
	endgroup
}

# Two entry points, because the pin needs a built .config:
#   (no args)      install only            -- used by the install step
#   pin            decide the commit only   -- used after the defconfig step
#   all            both
if [ "${KSU_VARIANT:-none}" = "none" ]; then
	info "KernelSU integration disabled"
else
	case "${1:-install}" in
		install) install_ksun ;;
		pin)
			# The probe needs out/.config, which only exists after
			# `make gki_defconfig` -- hence this separate entry point. The
			# ref is re-resolved here rather than carried over, so a manual
			# run of this step alone behaves the same.
			#
			# A pin that moves the checkout must also refresh every label the
			# install step wrote, or the artifact name would describe the
			# commit we rejected.
			glue_ksu_tree "$KSU_TREE_DIR"
			pin_susfs "$(ksu_ref_default)"
			export_env KSU_REF_RESOLVED "$(ksu_ref_default)"
			refresh_ksu_facts "$KSU_TREE_DIR" "$(ksu_ref_default)"
			;;
		all)
			install_ksun
			glue_ksu_tree "$KSU_TREE_DIR"
			pin_susfs "$(ksu_ref_default)"
			;;
		*) die "unknown kernelsu step '$1' (install | pin | all)" ;;
	esac
fi
