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
	local cc="${CLANG_PATH}/bin/clang"
	# Same as in build.sh: an inherited LOCALVERSION would be appended to the
	# module vermagic a second time, so the .ko would no longer match the
	# kernel it was built against.
	unset LOCALVERSION || true

	# 1. modules_prepare: prepares the out/ tree for external module builds
	#    (Module.symvers, .config, scripts rebuilt).
	# HOSTCFLAGS is relaxed here for the same reason as in build.sh: the
	# runner's host tools are compiled by AOSP clang, which turns warnings
	# that the distro compiler tolerates into errors.
	local hostcflags="${HOSTCFLAGS:--Wno-error}"
	(
		cd "$KERNEL_DIR"
		info "make modules_prepare"
		make -j"$(nproc --all)" O="$OUT" ARCH="$ARCH" CC="$cc" LLVM=1 LLVM_IAS=1 \
			HOSTCFLAGS="$hostcflags" modules_prepare
	) || { warn "modules_prepare failed"; return 1; }

	# 2. Build the module itself against the prepared out/ tree.
	#    KernelSU-Next's Makefile expects exactly this invocation:
	#      make -C $KDIR M=$PWD ARCH=arm64 CC=clang LLVM=1 LLVM_IAS=1 modules
	#
	#    KBUILD_MODPOST_WARN=1 is mandatory here, not a workaround: the module
	#    intentionally references unexported symbols (init_mm, __set_fixmap,
	#    copy_to_kernel_nofault, task_work_add, saved_boot_config, ...) and
	#    kernel/susfs/symbol_resolver.c resolves every one of them by name at
	#    load time through kallsyms/kprobe. modpost can only see the export
	#    table, so without this flag it aborts with "ERROR: modpost: ...
	#    undefined!" before the .ko is ever produced.
	# Include dirs and CONFIG_KSU_* defines mirrored from kernel/Kbuild,
	# because an external module build (KBUILD_EXTMOD) never parses it.
	local ksu_cflags="-Wno-strict-prototypes -Wno-int-conversion"
	ksu_cflags="$ksu_cflags -I${KSU_TREE}/kernel -I${KSU_TREE}/kernel/include"
	ksu_cflags="$ksu_cflags -I${KERNEL_DIR}/security/selinux"
	ksu_cflags="$ksu_cflags -I${KERNEL_DIR}/security/selinux/include"
	ksu_cflags="$ksu_cflags -I${OUT}/security/selinux"
	ksu_cflags="$ksu_cflags -include ${KERNEL_DIR}/include/uapi/asm-generic/errno.h"

	if [ -n "${KSU_EXTRA_CFLAGS:-}" ]; then
		ksu_cflags="$ksu_cflags ${KSU_EXTRA_CFLAGS}"
	fi

	info "building susfs_guard_lkm.ko against ${OUT}"
	if ! (
		cd "$KERNEL_DIR"
		# shellcheck disable=SC2086
		make -j"$(nproc --all)" -C "$OUT" M="$SUSFS_SRC" ARCH="$ARCH" \
			CC="$cc" LLVM=1 LLVM_IAS=1 KBUILD_MODPOST_WARN=1 \
			HOSTCFLAGS="$hostcflags" \
			KCFLAGS="$ksu_cflags" \
			modules
	); then
		warn "SUSFS LKM build failed (see the log above)"
		return 1
	fi

	# 3. Collect the artifact and record its version.
	local ko
	if ! ko=$(find_ko "$SUSFS_SRC"); then
		warn "susfs_guard_lkm.ko was not produced"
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
	endgroup
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
	is_true "${ENABLE_SUSFS:-false}" || { info "SUSFS disabled in profile"; exit 0; }
	build_susfs_lkm
fi
