#!/usr/bin/env bash
# Boot compatibility fixes for generic GKI kernels.
#
# Why this exists
# ---------------
# A generic GKI Image built from aosp-mirror/kernel_common does NOT share the
# exact KMI symbol CRCs of the vendor modules shipped on a device (WiFi,
# display, touch, audio, fingerprint ...). The kernel's module loader rejects
# any module whose symbol version CRC disagrees:
#
#     kernel/module.c (or kernel/module/version.c on 6.1+):
#     bad_version:
#         pr_warn("%s: disagrees about version of symbol %s\n", ...);
#         return 0;      <-- module rejected -> critical vendor driver missing
#                             -> boot hangs / bootloop
#
# Device-specific kernels (e.g. OnePlus vendor source) are built against the
# same KMI as their vendor modules, so they boot fine without this fix. Generic
# GKI builds need it. WildKernels ships the same fix as "Device Boot Fix"
# (Pzqqt's commit 2476d262) and gates it behind allow_version_mismatch.
#
# What this script does
# ---------------------
# Rewrites ONLY the `bad_version:` branch's `return 0;` to `return 1;`. The
# warning is kept, so the kernel still logs which symbols disagree (useful for
# diagnosis), but the module is allowed to load. This is idempotent, backed up,
# and gated by ALLOW_VERSION_MISMATCH (default: true for generic GKI builds).
#
# Usage:
#   bash scripts/boot-compat.sh          # apply (if enabled)
#   bash scripts/boot-compat.sh revert   # restore from backup
#   bash scripts/boot-compat.sh status   # report current state, change nothing

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
ACTION=${1:-apply}
BACKUP_SUFFIX=".pre-bootcompat"

# Newer GKI trees split module version checks into kernel/module/version.c;
# older ones keep them in kernel/module.c. Match WildKernels' split point.
target_for_version() {
	local kver=$1
	if ver_ge "$kver" "6.1"; then
		printf '%s' "${KERNEL_DIR}/kernel/module/version.c"
	else
		printf '%s' "${KERNEL_DIR}/kernel/module.c"
	fi
}

# Locate the file that actually contains the bad_version label. Prefer the
# version-derived path, fall back to the other one so an unusual tree layout
# does not silently skip the fix.
find_target() {
	local primary fallback kver
	kver=$(kernel_version "$KERNEL_DIR" || echo "5.10")
	primary=$(target_for_version "$kver")
	if [ -f "$primary" ] && grep -q 'bad_version:' "$primary"; then
		printf '%s' "$primary"
		return 0
	fi
	if [ "$primary" = "${KERNEL_DIR}/kernel/module/version.c" ]; then
		fallback="${KERNEL_DIR}/kernel/module.c"
	else
		fallback="${KERNEL_DIR}/kernel/module/version.c"
	fi
	if [ -f "$fallback" ] && grep -q 'bad_version:' "$fallback"; then
		printf '%s' "$fallback"
		return 0
	fi
	return 1
}

bad_version_patched() {
	local f=$1
	# Look at the lines right after bad_version: and see whether the first
	# return statement is already `return 1;`.
	grep -A6 'bad_version:' "$f" | grep -q 'return 1;'
}

do_apply() {
	if ! is_true "${ALLOW_VERSION_MISMATCH:-true}"; then
		info "ALLOW_VERSION_MISMATCH=false; skipping boot-compat patch"
		export_env BOOT_COMPAT_STATUS "disabled"
		return 0
	fi

	group "Boot compatibility (vendor module version check)"
	local target
	if ! target=$(find_target); then
		warn "could not find bad_version: in kernel/module.c or kernel/module/version.c"
		warn "boot-compat patch not applied; generic GKI builds may bootloop on this tree"
		export_env BOOT_COMPAT_STATUS "target-not-found"
		return 0
	fi

	if bad_version_patched "$target"; then
		ok "bad_version already force-loads modules ($(basename "$target")); nothing to do"
		export_env BOOT_COMPAT_STATUS "already-applied"
		summary "| Boot compat | already applied (${target#${KERNEL_DIR}/}) |"
		endgroup
		return 0
	fi

	# Keep a one-shot backup so this change is always reversible (the user's
	# workflow is: every change must be recoverable).
	if [ ! -f "${target}${BACKUP_SUFFIX}" ]; then
		cp -f "$target" "${target}${BACKUP_SUFFIX}"
		info "backup: ${target}${BACKUP_SUFFIX}"
	fi

	# From the bad_version: label, change only the first `return 0;` that
	# follows to `return 1;`. This is the exact sed WildKernels uses in
	# .github/actions/bypass-kernel/action.yml.
	sed -i '/bad_version:/{:a;n;/return 0;/{s/return 0;/return 1;/;b};ba}' "$target"

	if ! bad_version_patched "$target"; then
		# Restore immediately rather than leave a half-edited tree.
		[ -f "${target}${BACKUP_SUFFIX}" ] && cp -f "${target}${BACKUP_SUFFIX}" "$target"
		warn "could not patch bad_version: in ${target}; restored original"
		export_env BOOT_COMPAT_STATUS "failed"
		return 0
	fi

	ok "bad_version now force-loads version-mismatched modules (${target#${KERNEL_DIR}/})"
	info "warning is kept in dmesg: 'disagrees about version of symbol ... but ignored'"
	export_env BOOT_COMPAT_STATUS "applied"
	summary "| Boot compat | applied (${target#${KERNEL_DIR}/}) |"
	endgroup
}

do_revert() {
	group "Revert boot compatibility patch"
	local reverted=0 f
	for f in "${KERNEL_DIR}/kernel/module/version.c${BACKUP_SUFFIX}" \
	         "${KERNEL_DIR}/kernel/module.c${BACKUP_SUFFIX}"; do
		if [ -f "$f" ]; then
			mv -f "$f" "${f%${BACKUP_SUFFIX}}"
			ok "restored ${f%${BACKUP_SUFFIX}}"
			reverted=1
		fi
	done
	[ "$reverted" -eq 0 ] && info "no boot-compat backup found; nothing to revert"
	endgroup
}

do_status() {
	local target state
	if target=$(find_target); then
		if bad_version_patched "$target"; then
			state="applied"
		else
			state="not-applied"
		fi
		info "bad_version state: ${state} (${target#${KERNEL_DIR}/})"
	else
		info "bad_version target not found"
	fi
}

case "$ACTION" in
	apply)  do_apply ;;
	revert) do_revert ;;
	status) do_status ;;
	*) die "unknown boot-compat action '$ACTION' (apply | revert | status)" ;;
esac
