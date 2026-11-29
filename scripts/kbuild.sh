#!/usr/bin/env bash
# Make command line + kernel compilation, shared by build.sh and pinsusfs.sh.
#
# Sourced, never executed. It exists because the SUSFS auto-pin has to run
# *after* the defconfig (the probe needs out/.config) but *before* the long
# compile -- and two scripts both need to invoke make with exactly the same
# arguments. A second copy of this command line is how "the probe passed and
# the build still failed" happens.
#
# Expects from the caller: lib.sh and susfs.sh sourced, KERNEL_DIR, WORKSPACE,
# ARCH, OUT, KERNEL_CONFIG, CLANG_PATH, ENABLE_CCACHE, EXTRA_CMDS, CUSTOM_CMDS.

make_args() {
	printf '%s' "O=${OUT} ARCH=${ARCH}"
	[ -n "${CUSTOM_CMDS:-}" ] && printf ' %s' "$CUSTOM_CMDS"
	[ -n "${EXTRA_CMDS:-}" ]  && printf ' %s' "$EXTRA_CMDS"
	if is_true "${USE_LLVM:-false}"; then
		printf ' LLVM=1 LLVM_IAS=1'
	fi
}

# Host tools (resolve_btfids/libbpf, gendwarfksyms) are compiled with the host
# compiler, and AOSP clang turns their warnings into errors:
#   libbpf.c:10746: error: assigning to 'char *' from 'const char *'
#                   discards qualifiers [-Werror,...]
# which the script used to report as a plain "kernel build failed". The fix is
# to relax HOSTCFLAGS -- but it has to reach make as ONE argv entry containing
# spaces. It cannot ride inside make_args(): $args is expanded unquoted on
# purpose (several flags per word), so a `HOSTCFLAGS="a b"` written into that
# string arrives at make as three argv entries, "a and b" are stripped as
# unterminated quotes, and even the defconfig step dies at scripts/basic/fixdep
# with "/bin/sh: 1: Syntax error: Unterminated quoted string". So it goes in
# its own array element, after $args.
make_env_args() {
	HOST_ARGS=()
	[ -n "${HOSTCFLAGS:-}" ] && HOST_ARGS+=("HOSTCFLAGS=${HOSTCFLAGS}")
}

setup_kbuild() {
	export PATH="${CLANG_PATH:?CLANG_PATH must be set}/bin:${PATH}"
	export_env PATH "$PATH"
	# kbuild appends an *inherited* LOCALVERSION on top of the file's
	# CONFIG_LOCALVERSION (that is where 6.12.52-KSUN-SUSFS-KSUN-SUSFS came
	# from), and an empty inherited value silently *overrides* the file one.
	# config.sh no longer exports it; this keeps a stray caller from undoing
	# that.
	unset LOCALVERSION || true
	export KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-Github-Action}
	export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-ksun-susfs-builder}

	# Use the absolute clang path so ccache and make subprocesses (/bin/sh)
	# always find the compiler, even when free-disk-space removed system clang.
	local cc="${CLANG_PATH}/bin/clang" args
	args=$(make_args)
	make_env_args
	if is_true "${ENABLE_CCACHE:-true}" && command -v ccache >/dev/null; then
		export CCACHE_DIR="${CCACHE_DIR:-${WORKSPACE}/.ccache}"
		export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-2G}"
		# Hardlinking the cached object into the build tree fails with
		# EPERM when cache and out/ live on different filesystems.
		#
		# The value must be "true"/"false": ccache >= 4.10 parses the env var
		# as a boolean and aborts on anything else
		#   ccache: error: CCACHE_HARDLINK: invalid boolean environment
		#                  variable value "false"
		# which is exactly what took the whole cache down on every job. The
		# workflow used to export CCACHE_HARDLINK=false (an invalid boolean)
		# and this line kept it broken; CCACHE_NOHARDLINK is the spelling that
		# actually disables it.
		export CCACHE_HARDLINK=true
		export CCACHE_NOHARDLINK=true
		mkdir -p "$CCACHE_DIR"
		# End-to-end smoke test of the wrapper. A broken cache must degrade to
		# plain clang instead of turning into a failed kernel build, but print
		# why: a silent skip once cost a whole build cycle to diagnose.
		local ccache_out
		if ccache_out=$(ccache "${CLANG_PATH}/bin/clang" --version 2>&1); then
			cc="ccache ${CLANG_PATH}/bin/clang"
			info "ccache enabled (dir: ${CCACHE_DIR})"
		else
			warn "ccache smoke test failed; continuing without ccache"
			printf '%s\n' "$ccache_out" | tail -n 5 | sed 's/^/    /' >&2
		fi
	fi

	cd "$KERNEL_DIR"

	# Keep the release string clean: strip the "-dirty" suffix that kbuild
	# appends once the KernelSU-Next installer touches tracked files.
	if is_true "${REMOVE_DIRTY_STRING:-true}"; then
		sed -i 's/-dirty//g' "${KERNEL_DIR}/scripts/setlocalversion" 2>/dev/null || true
	fi

	# Several vendor trees reuse the DISABLE_LTO make variable for compiler
	# flags ("-fno-lto"); leave Kbuild to own the name after the defconfig step.
	unset DISABLE_LTO || true

	KBUILD_CC=$cc
	KBUILD_ARGS=$args
}

generate_defconfig() {
	group "Generating ${KERNEL_CONFIG}"
	setup_kbuild
	info "make ${KBUILD_ARGS} ${HOST_ARGS[*]} ${KERNEL_CONFIG}"
	# shellcheck disable=SC2086
	make -j"$(nproc --all)" CC="$KBUILD_CC" $KBUILD_ARGS "${HOST_ARGS[@]}" "${KERNEL_CONFIG}" || die "defconfig generation failed"
	[ -f "${OUT}/.config" ] || die "defconfig completed without creating ${OUT}/.config"
	ok "generated ${OUT}/.config"
	endgroup
}

build_kernel() {
	group "Building kernel ${KERNEL_SOURCE_BRANCH}"
	setup_kbuild
	if [ ! -f "${OUT}/.config" ]; then
		warn "${OUT}/.config is missing; generating it before the compile"
		info "make ${KBUILD_ARGS} ${HOST_ARGS[*]} ${KERNEL_CONFIG}"
		# shellcheck disable=SC2086
		make -j"$(nproc --all)" CC="$KBUILD_CC" $KBUILD_ARGS "${HOST_ARGS[@]}" "${KERNEL_CONFIG}" || die "defconfig generation failed"
	fi

	info "make ${KBUILD_ARGS} ${HOST_ARGS[*]}"
	# shellcheck disable=SC2086
	make -j"$(nproc --all)" CC="$KBUILD_CC" $KBUILD_ARGS "${HOST_ARGS[@]}" || die "kernel build failed"

	# GKI devices need the vendor modules too (WiFi / audio / touch).
	if is_true "${BUILD_MODULES:-false}"; then
		info "make modules"
		# shellcheck disable=SC2086
		make -j"$(nproc --all)" CC="$KBUILD_CC" $KBUILD_ARGS "${HOST_ARGS[@]}" modules || die "modules build failed"
	fi

	# KernelSU-Next SUSFS comes as an LKM; build it now against this tree.
	#
	# Its failure must not swallow the kernel we just spent an hour building:
	# the Image is valid on its own and one can always load a matching LKM
	# later. Record the outcome and let check_output report it.
	if is_true "${ENABLE_SUSFS:-false}"; then
		if build_susfs_lkm; then
			export_env SUSFS_BUILD_OK true
		else
			warn "SUSFS LKM build failed; kernel image is still usable"
			export_env SUSFS_BUILD_OK false
		fi
	fi
	endgroup
}

