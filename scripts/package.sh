#!/usr/bin/env bash
# Package build output.
#
# Produces:
#   1) AnyKernel3 zip  -> Image (+ dtbo) + susfs_guard_lkm.ko + flash notes.
#      Flashable from a custom recovery, or with KernelFlasher (which only
#      needs the zip on internal storage).
#   2) (optional) raw Image / boot.img artifacts (UPLOAD_RAW_IMAGES).

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

KERNEL_DIR=${KERNEL_DIR:?KERNEL_DIR must be set}
WORKSPACE=${WORKSPACE:-$(cd "${KERNEL_DIR}/.." && pwd)}
ARCH=${ARCH:-arm64}
BOOT_OUT="${KERNEL_DIR}/out/arch/${ARCH}/boot"
AK3="${WORKSPACE}/AnyKernel3"
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

make_anykernel3() {
	group "Building AnyKernel3 package"
	rm -rf "$AK3"

	retry 3 git clone -q --depth=1 https://github.com/osm0sis/AnyKernel3 "$AK3" \
		|| die "failed to clone AnyKernel3"

	# This zip is flashed deliberately by the person who built it; the
	# device's ro.product.device is unknown at build time.
	sed -i 's/do.devicecheck=1/do.devicecheck=0/g' "${AK3}/anykernel.sh"
	sed -i 's!BLOCK=/dev/block/platform/omap/omap_hsmmc.0/by-name/boot;!BLOCK=auto;!g' "${AK3}/anykernel.sh"
	sed -i 's/IS_SLOT_DEVICE=0;/is_slot_device=auto;/g' "${AK3}/anykernel.sh"

	cp "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${AK3}/" \
		|| die "kernel image missing at ${BOOT_OUT}/${KERNEL_IMAGE_NAME}"
	if is_true "${CHECK_DTBO_IS_OK:-false}"; then
		cp "${BOOT_OUT}/dtbo.img" "${AK3}/"
	fi

	# Bundle the SUSFS LKM next to the kernel so one zip carries everything.
	# A failed LKM build must not cost us the flashable kernel zip: the Image
	# alone is already useful, and a matching .ko can be added later.
	if is_true "${ENABLE_SUSFS:-false}" && [ ! -f "${SUSFS_KO:-/nonexistent}" ]; then
		warn "SUSFS_KO missing (${SUSFS_KO:-unset}); packaging the kernel without the LKM"
		ENABLE_SUSFS=false
	fi
	if is_true "${ENABLE_SUSFS:-false}"; then
		cp "${SUSFS_KO}" "${AK3}/susfs_guard_lkm.ko"
		cp "${REPO_ROOT}/anykernel/susfs-load.sh" "${AK3}/susfs-load.sh"

		# AnyKernel3 extracts the zip root into /tmp/anykernel and runs in
		# recovery with /data mounted. Stage the module where ksud can load it.
		#
		# DO NOT install a boot-time autoload hook here. The SUSFS LKM hooks the
		# kernel directly (kprobes/HooKern) at insmod time; on a device whose
		# vendor KMI does not match (e.g. flashing an Android 16 / 6.12 kernel
		# on an Android 15 / 6.6 device) that load can panic the kernel and
		# bootloop the phone. Autoload is OPT-IN: the user first loads once by
		# hand, confirms /proc/susfs_kstat exists and the device is stable, then
		# runs `susfs-load.sh --install` to make it persistent. This is safe by
		# default and still one command away for people who want it.
		cat >>"${AK3}/anykernel.sh" <<'AK3EOF'

# ---- GKI_KernelSU-Next_SUSFS: stage the SUSFS LKM (opt-in autoload) ----------
ui_print "- Staging susfs_guard_lkm.ko"
mkdir -p /data/adb/ksu
if [ -f /tmp/anykernel/susfs_guard_lkm.ko ]; then
  cp -f /tmp/anykernel/susfs_guard_lkm.ko /data/adb/ksu/susfs_guard_lkm.ko
  chmod 0644 /data/adb/ksu/susfs_guard_lkm.ko
  chown root:root /data/adb/ksu/susfs_guard_lkm.ko 2>/dev/null || true
  chcon u:object_r:system_data_file:s0 /data/adb/ksu/susfs_guard_lkm.ko 2>/dev/null || true
  ui_print "- Copied to /data/adb/ksu/susfs_guard_lkm.ko"
  # Bundle the loader/diagnostic script on-device for manual use.
  if [ -f /tmp/anykernel/susfs-load.sh ]; then
    cp -f /tmp/anykernel/susfs-load.sh /data/adb/ksu/susfs-load.sh
    chmod 0755 /data/adb/ksu/susfs-load.sh
  fi
  # Defensive cleanup: if a previous build installed an autoload hook, remove
  # it so this flash returns to a safe, boot-stable state. The user can opt in
  # again with `sh /data/adb/ksu/susfs-load.sh --install`.
  rm -f /data/adb/service.d/susfs-autoload.sh /data/adb/ksu/susfs-autoload.sh 2>/dev/null
  ui_print "- SUSFS autoload is OFF (opt-in: susfs-load.sh --install)"
else
  ui_print "! susfs_guard_lkm.ko missing from this zip"
fi
# ---- end staging -------------------------------------------------------------
AK3EOF

		cat >"${AK3}/README.txt" <<EOF
GKI kernel with KernelSU-Next + SUSFS ${SUSFS_VERSION:-2.3.x}
Kernel release: ${KERNEL_RELEASE:-unknown}

How to flash:
  1. Flash this zip from a custom recovery, or open KernelFlasher and flash
     the zip directly (it repacks your stock boot).
  2. Reboot. Open the KernelSU-Next manager; the kernel should be reported
     and root should work.

SUSFS is staged but NOT loaded automatically (opt-in):
  The zip puts susfs_guard_lkm.ko and susfs-load.sh at /data/adb/ksu/.
  Nothing runs at boot by default, so a bad KMI match cannot bootloop you.

  1. Load once and CHECK the device is stable:
       adb shell su -c "sh /data/adb/ksu/susfs-load.sh"
       adb shell su -c "ls /proc/susfs_kstat"    # present = loaded OK
  2. Only if that works and the device stays up, make it persistent:
       adb shell su -c "sh /data/adb/ksu/susfs-load.sh --install"
  3. If you ever bootloop after enabling it, delete the hook from recovery:
       /data/adb/service.d/susfs-autoload.sh

  Diagnose anytime: sh /data/adb/ksu/susfs-load.sh --status

WARNING: this kernel must match your device's Android/KMI generation.
  A 6.12 (Android 16) kernel on a 6.6 (Android 15) device WILL bootloop,
  because vendor modules (wifi/display/touch) are ABI-incompatible. Use the
  kernel version that matches your device's Android version.
EOF
	fi

	rm -rf "${AK3}/.git" "${AK3}/.github" "${AK3}/README.md" "${AK3}/LICENSE"
	ok "AnyKernel3 package assembled"
	endgroup
}

# Boot image repacking is opt-in (BUILD_BOOT_IMG=true); it needs an unpack/
# repack tool. We shell out to the widely-used mkbootimg scripts and keep the
# step honest about what it needs.
make_boot_image() {
	is_true "${BUILD_BOOT_IMG:-false}" || return 0
	group "Repacking boot image"

	local tools="${WORKSPACE}/tools"
	[ -f "${tools}/unpack_bootimg.py" ] || [ -f "${tools}/mkbootimg.py" ] \
		|| die "mkbootimg tools not found at ${tools} (fetch them yourself:
       git clone https://github.com/cclaude77/mkbootimg_tools ${tools})"

	fetch "${SOURCE_BOOT_IMAGE:?SOURCE_BOOT_IMAGE required}" "${WORKSPACE}/boot-source.img"

	local fmt
	cd "$WORKSPACE"
	fmt=$(python3 "${tools}/unpack_bootimg.py" --boot_img boot-source.img --format mkbootimg) \
		|| die "failed to read the source boot image"
	info "source boot image args: ${fmt}"

	python3 "${tools}/unpack_bootimg.py" --boot_img boot-source.img >/dev/null \
		|| die "failed to unpack the source boot image"

	cp "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${WORKSPACE}/out/kernel" \
		|| die "could not stage the new kernel into the unpacked ramdisk"

	# shellcheck disable=SC2086
	python3 "${tools}/mkbootimg.py" $fmt -o boot.img || die "mkbootimg failed"
	[ -s "${WORKSPACE}/boot.img" ] || die "boot.img was not produced"

	ok "boot.img built ($(du -h "${WORKSPACE}/boot.img" | cut -f1))"
	export_env MAKE_BOOT_IMAGE_IS_OK true
	endgroup
}

write_summary() {
	summary ""
	summary "### Build artifacts"
	summary ""
	summary "| Artifact | Size |"
	summary "| --- | --- |"
	local f
	for f in "${BOOT_OUT}/${KERNEL_IMAGE_NAME}" "${BOOT_OUT}/dtbo.img" "${WORKSPACE}/boot.img" \
	         "${SUSFS_KO:-}"; do
		[ -f "$f" ] && summary "| \`$(basename "$f")\` | $(du -h "$f" | cut -f1) |"
	done
	[ -d "$AK3" ] && summary "| \`AnyKernel3\` (flashable zip) | $(du -sh "$AK3" | cut -f1) |"
	summary ""
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	case "${1:-all}" in
		anykernel3) make_anykernel3 ;;
		bootimg)    make_boot_image ;;
		all)       make_anykernel3; make_boot_image; write_summary ;;
		*) die "unknown package step '$1'" ;;
	esac
fi
