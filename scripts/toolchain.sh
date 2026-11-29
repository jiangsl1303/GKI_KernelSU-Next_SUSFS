#!/usr/bin/env bash
# Set up the clang toolchain (AOSP prebuilt, from the branch/version pair in
# the active profile).
#
# AOSP publishes per-branch archives:
#   https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86
#     /+archive/<CLANG_BRANCH>/clang-<CLANG_VERSION>.tar.gz
#
# Verified working pairs against aosp-mirror/kernel_common (2026-07):
#   main-kernel-2025        r547379   -> 5.10 / 5.15 / 6.1 / 6.6 / 6.12
#   main-kernel-build-2024  r510928   -> fallback
#
# Set USE_CUSTOM_CLANG=true + CUSTOM_CLANG_SOURCE=<zip|tar.xz|tar.gz URL> to
# use your own toolchain instead.

set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORKSPACE=${WORKSPACE:?WORKSPACE must be set}
CLANG_PATH="${WORKSPACE}/clang"

group "Setting up clang toolchain"

if is_true "${USE_CUSTOM_CLANG:-false}"; then
	: "${CUSTOM_CLANG_SOURCE:?CUSTOM_CLANG_SOURCE required when USE_CUSTOM_CLANG=true}"
	info "custom clang: ${CUSTOM_CLANG_SOURCE}"
	mkdir -p "$CLANG_PATH"
	fetch "$CUSTOM_CLANG_SOURCE" "${WORKSPACE}/clang-archive"
	extract_archive "${WORKSPACE}/clang-archive" "$CLANG_PATH"
else
	: "${CLANG_BRANCH:?CLANG_BRANCH not set in profile}"
	: "${CLANG_VERSION:?CLANG_VERSION not set in profile}"

	url="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/${CLANG_BRANCH}/clang-${CLANG_VERSION}.tar.gz"
	info "clang ${CLANG_VERSION} from ${CLANG_BRANCH}"

	# The archive top level IS bin/lib/lib64, so extract into CLANG_PATH itself.
	#
	# fetch() already gzip -t's the file, but a byte-perfect archive can still
	# fail to extract (truncated member data that the gzip trailer covers).
	# One retry with a fresh download is far cheaper than a 60-minute job.
	mkdir -p "$CLANG_PATH"
	for attempt in 1 2 3; do
		fetch "$url" "${WORKSPACE}/clang.tar.gz"
		if tar -C "$CLANG_PATH" -xzf "${WORKSPACE}/clang.tar.gz"; then
			rm -f "${WORKSPACE}/clang.tar.gz"
			break
		fi
		if [ "$attempt" -eq 3 ]; then
			die "could not extract the clang archive after 3 downloads"
		fi
		warn "extract failed (attempt ${attempt}/3); discarding and re-downloading"
		rm -rf "$CLANG_PATH"/* "${WORKSPACE}/clang.tar.gz"
		sleep 10
	done
fi

# Normalize: if the binary ended up nested one level deeper, point at that.
if [ ! -x "${CLANG_PATH}/bin/clang" ]; then
	found=$(find "$CLANG_PATH" -maxdepth 3 -type f -name clang -perm -u+x | head -n1)
	[ -n "$found" ] || die "no clang binary under ${CLANG_PATH}"
	CLANG_PATH=$(dirname "$(dirname "$found")")
fi

export_env CLANG_PATH "$CLANG_PATH"

# Persist the updated PATH so that later workflow steps (ccache-action,
# build.sh) and their child processes (make → /bin/sh → ccache → clang)
# all find the clang binary. free-disk-space removes the system clang
# packages, so CLANG_PATH/bin must be on PATH for every subsequent step.
export PATH="${CLANG_PATH}/bin:${PATH}"
export_env PATH "$PATH"

ok "clang ready: ${CLANG_PATH}/bin/clang"
"${CLANG_PATH}/bin/clang" --version | head -n2 || true
endgroup

# --------------------------------------------------------------- host tools ---
# host tools (tools/bpf/resolve_btfids -> libbpf, gendwarfksyms) are compiled
# with the *host* compiler from the same LLVM=1 make. AOSP clang is newer and
# stricter than the runner's gcc/clang, and several GKI trees carry host-side
# code that only warns there:
#
#   libbpf.c:10746:14: error: assigning to 'char *' from 'const char *'
#                      discards qualifiers [-Werror,-Wincompatible-pointer-...]
#
# That killed 6.1 and 6.12 mid-`resolve_btfids`, i.e. a *host tool* failure
# was reported as "kernel build failed". HOSTCFLAGS is passed explicitly to
# every host compile (HOSTCFLAGS is not inherited from KBUILD_CFLAGS, and
# KBUILD_HOSTCFLAGS is overwritten by the kernel Makefile), so this is the
# supported place to relax it for host objects only -- the target kernel keeps
# its normal warning policy.
if [ -n "${GITHUB_ENV:-}" ]; then
	{
		echo "HOSTCFLAGS<<__GHEOF_HOSTCFLAGS__"
		echo "-Wno-error -Wno-incompatible-pointer-types-discards-qualifiers -Wno-strict-prototypes"
		echo "__GHEOF_HOSTCFLAGS__"
	} >>"$GITHUB_ENV"
fi
export HOSTCFLAGS="${HOSTCFLAGS:+$HOSTCFLAGS }-Wno-error -Wno-incompatible-pointer-types-discards-qualifiers -Wno-strict-prototypes"
info "host flags relaxed for build-time tools: ${HOSTCFLAGS}"
