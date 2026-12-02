#!/usr/bin/env bash
# Build the KernelSU-Next SUSFS LKM (susfs_guard_lkm.ko).
#
# KernelSU-Next ships SUSFS in-tree since v2.x as a loadable kernel module:
#   KernelSU-Next/kernel/susfs/  -> obj-m += susfs_guard_lkm.ko
# It is loaded at runtime with `ksud insmod <path>` and relocates unexported
# symbols itself through kallsyms (hence CONFIG_KALLSYMS_ALL=y in the kernel).
#
# The module must be built against the exact same out/ tree as the kernel,
# after `make modules_prepare`. This script runs after the kernel build.
#
# Two facts about the KernelSU-Next dev tree make this less trivial than the
# upstream snippet suggests:
#
#   1) kernel/susfs/Makefile is a *standalone* Kbuild file: it declares
#      `obj-m += susfs_guard_lkm.o` itself. `make -C $KDIR M=.../susfs` reads
#      exactly that, which is why the M= form below is the only correct one.
#      Folding it into kernel/Makefile instead collides with kernelsu-objs.
#
#   2) kernel/Kbuild is where the include paths and the KSU_KERNEL_DIR pin
#      live. An external module build never parses it, so every -I and every
#      CONFIG_KSU_* define it adds has to be reproduced here. Missing them is
#      what a "No rule to make target .../preinit/runner.c" or a stray
#      `#include "uapi/app_profile.h"` failure looks like.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
ARCH=${ARCH:-arm64}
OUT="${KERNEL_DIR}/out"
KSU_TREE="${KERNEL_DIR}/KernelSU-Next"
SUSFS_SRC="${KSU_TREE}/kernel/susfs"

# Build the module against the prepared out/ tree.
#
# Extracted so the SUSFS picker (scripts/pick_susfs_commit.py) can call it for
# "does this commit compile here?" and get the same flags as the real build.
# Keeping two copies of this command line is how a probe can pass and the
# build that follows still fail.
#
#   1. modules_prepare prepares out/ for external module builds (Module.symvers,
#      .config, scripts rebuilt).
#   2. The module itself. KernelSU-Next's Makefile expects exactly this form:
#        make -C $KDIR M=$PWD ARCH=arm64 CC=clang LLVM=1 LLVM_IAS=1 modules
#
#      KBUILD_MODPOST_WARN=1 is mandatory here, not a workaround: the module
#      intentionally references unexported symbols (init_mm, __set_fixmap,
#      copy_to_kernel_nofault, task_work_add, saved_boot_config, ...) and
#      kernel/susfs/symbol_resolver.c resolves every one of them by name at
#      load time through kallsyms/kprobe. modpost can only see the export
#      table, so without this flag it aborts with "ERROR: modpost: ...
#      undefined!" before the .ko is ever produced.
#
# Include dirs and CONFIG_KSU_* defines are mirrored from kernel/Kbuild,
# because an external module build (KBUILD_EXTMOD) never parses it.
susfs_extra_cflags() {
	local tree=${1:-$KSU_TREE}
	printf '%s' "-Wno-strict-prototypes -Wno-int-conversion"
	printf ' -I%s/kernel -I%s/kernel/include' "$tree" "$tree"
	printf ' -I%s/security/selinux -I%s/security/selinux/include' "$KERNEL_DIR" "$KERNEL_DIR"
	printf ' -I%s/security/selinux' "$OUT"
	printf ' -include %s/include/uapi/asm-generic/errno.h' "$KERNEL_DIR"
	[ -n "${KSU_EXTRA_CFLAGS:-}" ] && printf ' %s' "$KSU_EXTRA_CFLAGS"
	return 0
}

# susfs_make_modules <path-to-kernel/susfs> <prepare|module>
# Returns make's exit status; callers decide whether that is fatal.
susfs_make_modules() {
	local src=${1:?susfs source dir required}
	local phase=${2:-module}
	local hostcflags ksu_cflags
	hostcflags="${HOSTCFLAGS:--Wno-error}"
	ksu_cflags=$(susfs_extra_cflags "$(dirname "$(dirname "$src")")")
	[ -n "${ARCH:-}" ] || ARCH=arm64

	if [ "$phase" = "prepare" ]; then
		(
			cd "$KERNEL_DIR"
			make -j"$(nproc --all)" O="$OUT" ARCH="$ARCH" \
				CC="${CLANG_PATH:?CLANG_PATH must be set}/bin/clang" \
				LLVM=1 LLVM_IAS=1 HOSTCFLAGS="$hostcflags" modules_prepare
		)
		return $?
	fi

	(
		cd "$KERNEL_DIR"
		# shellcheck disable=SC2086
		make -j"$(nproc --all)" -C "$OUT" M="$src" ARCH="$ARCH" \
			CC="${CLANG_PATH:?CLANG_PATH must be set}/bin/clang" \
			LLVM=1 LLVM_IAS=1 KBUILD_MODPOST_WARN=1 \
			HOSTCFLAGS="$hostcflags" \
			KCFLAGS="$ksu_cflags" \
			modules
	)
}

build_susfs_lkm() {
	group "Building SUSFS LKM"

	if [ ! -d "$SUSFS_SRC" ]; then
		warn "SUSFS sources not found at ${SUSFS_SRC} (KSU_REF must point at a ref that ships kernel/susfs/, i.e. dev); skipping"
		return 1
	fi
	if [ ! -f "${OUT}/.config" ]; then
		warn "no ${OUT}/.config; the kernel must be built before the LKM; skipping"
		return 1
	fi

	export PATH="${CLANG_PATH:?CLANG_PATH must be set}/bin:${PATH}"

	# Same as in build.sh: an inherited LOCALVERSION would be appended to the
	# module vermagic a second time, so the .ko would no longer match the
	# kernel it was built against.
	unset LOCALVERSION || true

	info "make modules_prepare"
	susfs_make_modules "$SUSFS_SRC" prepare \
		|| { warn "modules_prepare failed"; return 1; }

	info "building susfs_guard_lkm.ko against ${OUT}"
	if ! susfs_make_modules "$SUSFS_SRC" module; then
		warn "SUSFS LKM build failed (see the log above)"
		return 1
	fi

	# 3. Collect the artifact and record its version.
	local ko
	if ! ko=$(find_ko "$SUSFS_SRC"); then
		warn "susfs_guard_lkm.ko was not produced"
		return 1
	fi
	# find_ko may return a stale .ko from an earlier probe of a different
	# commit; only trust one that is newer than this run.
	if [ "$ko" -ot "${OUT}/.config" ]; then
		warn "found only a stale ${ko}; treating the LKM build as failed"
		return 1
	fi
	mkdir -p "${WORKSPACE}/artifacts"
	cp -f "$ko" "${WORKSPACE}/artifacts/susfs_guard_lkm.ko"
	ok "SUSFS LKM: ${ko} ($(du -h "$ko" | cut -f1))"

	# Version strings: the LKM banner (susfs_core.h) and the SUSFS ABI
	# version (susfs_abi.h). Both moved over the dev branch's life, so look
	# for them instead of hard-coding one header.
	local lkm_ver abi_ver f
	lkm_ver=""
	for f in "${SUSFS_SRC}/susfs_core.h" "${SUSFS_SRC}/susfs.h"; do
		[ -f "$f" ] || continue
		lkm_ver=$(sed -nE 's/^#define[[:space:]]+SUSFS_LKM_VERSION[[:space:]]+"([^"]+)".*/\1/p' "$f" | head -n1)
		[ -n "$lkm_ver" ] && break
	done
	abi_ver=""
	for f in "${SUSFS_SRC}/susfs_abi.h" "${SUSFS_SRC}/susfs.h"; do
		[ -f "$f" ] || continue
		abi_ver=$(sed -nE 's/^#define[[:space:]]+SUSFS_VERSION_STR[[:space:]]+"([^"]+)".*/\1/p' "$f" | head -n1)
		[ -n "$abi_ver" ] && break
	done
	export_env SUSFS_LKM_VERSION "$lkm_ver"
	export_env SUSFS_VERSION "${abi_ver:-$lkm_ver}"
	info "SUSFS: ${SUSFS_VERSION:-unknown} (LKM ${lkm_ver:-unknown})"

	export_env SUSFS_KO "${WORKSPACE}/artifacts/susfs_guard_lkm.ko"
	summary "| SUSFS module | \`susfs_guard_lkm.ko\` (\`${SUSFS_VERSION:-unknown}\`) |"

	# Build-time vermagic assertion. This LKM is loaded on-device with
	# `ksud insmod`, which absolutizes its ~124 unexported symbols against the
	# running kernel's kallsyms. A vermagic mismatch is silent at build time
	# but makes the module permanently fail to load with
	#   "disagrees about version of symbol" / "vermagic mismatch" --
	# i.e. a kernel that boots fine with SUSFS simply never working. Catch it
	# here while we still have both halves in hand. Non-fatal: the kernel
	# image stays flashable without the LKM.
	local ko_vermagic kver
	ko_vermagic=$(strings "$ko" 2>/dev/null | sed -nE 's/^vermagic=([^ ]+).*/\1/p' | head -n1)
	kver=$(sed -nE 's/.*UTS_RELEASE[[:space:]]+"([^"]+)".*/\1/p' \
		"${OUT}/include/generated/utsrelease.h" 2>/dev/null | head -n1)
	if [ -n "$ko_vermagic" ] && [ -n "$kver" ]; then
		case "$ko_vermagic" in
			"$kver"*) ok "SUSFS LKM vermagic matches kernel (${kver})" ;;
			*)
				warn "SUSFS LKM vermagic '${ko_vermagic}' does NOT match kernel '${kver}'."
				warn "  This module will be rejected by ksud insmod on-device (SUSFS will not load)."
				warn "  Cause: a stale .ko from an earlier probe, or LOCALVERSION drift between kernel and module builds."
				export_env SUSFS_VERMAGIC_MATCH false
				;;
		esac
	else
		warn "could not verify SUSFS LKM vermagic (ko='${ko_vermagic}', kernel='${kver}'); skipping assertion"
	fi
	endgroup
}

# Only build when executed, never when sourced for susfs_extra_cflags().
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	is_true "${ENABLE_SUSFS:-false}" || { info "SUSFS disabled in profile"; exit 0; }
	# Degrade, do not abort: a missing .ko still leaves a flasheable kernel.
	if build_susfs_lkm; then
		export_env SUSFS_BUILD_OK true
	else
		warn "SUSFS LKM not built; the kernel image is still usable"
		export_env SUSFS_BUILD_OK false
	fi
fi
