#!/system/bin/sh
# susfs-load.sh -- load the KernelSU-Next SUSFS LKM and (optionally) hook it
# into boot.  Works under KernelSU's /system/bin/sh (toybox).
#
# Usage (as root, from adb shell or a terminal on the device):
#   sh susfs-load.sh                     # diagnose + load once, right now
#   sh susfs-load.sh /path/to/x.ko       # load a specific module file
#   sh susfs-load.sh --install           # install a boot-time autoload hook
#   sh susfs-load.sh --uninstall         # remove the boot-time hook
#   sh susfs-load.sh --status            # diagnose only, do not load
#
# IMPORTANT (why plain `insmod` fails):
#   KernelSU-Next's SUSFS LKM imports ~124 kernel symbols that most modules
#   never touch.  The image is shipped with those as SHN_UNDEF; a loader must
#   absolutize them against the running kernel's /proc/kallsyms at load time.
#   `ksud insmod` (and the bundled `susfs_insmod`) do exactly that.  A plain
#   `insmod` leaves them at 0 and the module refuses to load, printing
#   "this image was not absolutized before init_module()".  So ALWAYS use
#   ksud insmod -- this script does.
#
# Autoload is OPT-IN -- do not enable it blindly:
#   The LKM hooks the kernel at insmod time. On a device whose vendor KMI does
#   not match this kernel (e.g. an Android 16 / 6.12 kernel on an Android 15 /
#   6.6 device) a load can panic the kernel -> bootloop. So FIRST run this
#   script with no args, confirm /proc/susfs_kstat appears and the device is
#   stable, and ONLY THEN run `--install` to make it persistent.
#   If you bootloop after --install, delete /data/adb/service.d/susfs-autoload.sh
#   from recovery.
#
# Where the autoload hook goes:
#   /data/adb/service.d/ is KernelSU's standard late-start script directory.
#   /data/adb/ksu/ is KernelSU's data dir and is NOT executed; older builds of
#   this script wrote the hook there, which silently never ran.  --install
#   now writes to service.d and removes any stale hook in the old location.

MODULE_DEFAULT=/data/adb/ksu/susfs_guard_lkm.ko
HOOK_DIR=/data/adb/service.d
HOOK="$HOOK_DIR/susfs-autoload.sh"
STALE_HOOK=/data/adb/ksu/susfs-autoload.sh

find_ksud() {
	if [ -x /data/adb/ksu/bin/ksud ]; then
		echo /data/adb/ksu/bin/ksud
		return
	fi
	if [ -x /data/adb/bin/ksud ]; then
		echo /data/adb/bin/ksud
		return
	fi
	k=$(command -v ksud 2>/dev/null)
	[ -n "$k" ] && echo "$k" || echo ""
}

find_module() {
	m="$1"
	[ -n "$m" ] || for m in "$MODULE_DEFAULT" /sdcard/susfs_guard_lkm.ko \
	                       /data/local/tmp/susfs_guard_lkm.ko; do
		[ -f "$m" ] && break
	done
	echo "$m"
}

# diag -- print everything needed to see WHY a load would fail.
diag() {
	echo "=== SUSFS diagnostics ==="
	echo "kernel release : $(uname -r 2>/dev/null)"
	KSUD=$(find_ksud)
	echo "ksud           : ${KSUD:-NOT FOUND}"
	if [ -n "$KSUD" ]; then
		$KSUD version 2>&1 | head -2 | sed 's/^/  ksud: /'
	fi
	if [ -e /proc/susfs_kstat ]; then
		echo "susfs status   : LOADED (/proc/susfs_kstat exists)"
		cat /proc/susfs_kstat 2>/dev/null
	else
		echo "susfs status   : NOT loaded"
	fi
	echo "kallsyms       : $([ -r /proc/kallsyms ] && echo readable || echo NOT readable)"
	m=$(find_module "")
	if [ -f "$m" ]; then
		echo "module         : $m"
		ls -l "$m" 2>/dev/null
		# vermagic lives in .modinfo as a NUL-terminated string.
		mv=$(grep -aoE 'vermagic=[^ ]+' "$m" 2>/dev/null | head -1 | cut -d= -f2)
		echo "module vermagic: ${mv:-unknown}"
		kr=$(uname -r 2>/dev/null)
		if [ -n "$mv" ] && [ -n "$kr" ]; then
			case "$mv" in
				"$kr"*) echo "vermagic match : YES" ;;
				*) echo "vermagic match : NO -- module is for a DIFFERENT kernel" ;;
			esac
		fi
	else
		echo "module         : NOT FOUND (looked at $MODULE_DEFAULT)"
	fi
	echo "autoload hook  : $([ -f "$HOOK" ] && echo "$HOOK" || echo absent)"
}

load_once() {
	m=$(find_module "$1")
	if [ ! -f "$m" ]; then
		echo "module not found (looked at $MODULE_DEFAULT)" >&2
		diag
		exit 1
	fi
	if [ -e /proc/susfs_kstat ]; then
		echo "SUSFS already loaded:"; cat /proc/susfs_kstat 2>/dev/null; exit 0
	fi
	KSUD=$(find_ksud)
	if [ -z "$KSUD" ]; then
		echo "ksud not found -- install the KernelSU-Next manager first" >&2
		diag
		exit 1
	fi
	echo "loading $m via $KSUD insmod ..."
	out=$("$KSUD" insmod "$m" 2>&1); rc=$?
	if [ -n "$out" ]; then printf '%s\n' "$out"; fi
	if [ "$rc" -ne 0 ]; then
		echo "ksud insmod FAILED (exit $rc)" >&2
		echo "--- dmesg (susfs/vermagic/symbol) ---" >&2
		dmesg 2>/dev/null | grep -iE 'susfs|vermagic|disagree|unknown symbol|absolutiz' | tail -20 >&2
		diag
		exit 1
	fi
	if [ -e /proc/susfs_kstat ]; then
		echo "SUSFS loaded OK: $m"
		cat /proc/susfs_kstat 2>/dev/null
		exit 0
	fi
	echo "ksud insmod returned success but /proc/susfs_kstat is missing" >&2
	echo "--- dmesg (susfs) ---" >&2
	dmesg 2>/dev/null | grep -iE 'susfs|refusing to load' | tail -30 >&2
	diag
	exit 1
}

install_hook() {
	m=$(find_module "$1")
	if [ ! -f "$m" ]; then
		echo "module not found: $m" >&2
		exit 1
	fi
	mkdir -p "$HOOK_DIR" 2>/dev/null || {
		echo "cannot create $HOOK_DIR" >&2; exit 1;
	}
	KSUD=$(find_ksud)
	[ -n "$KSUD" ] || KSUD=/data/adb/ksu/bin/ksud
	cat >"$HOOK" <<EOF
#!/system/bin/sh
# KernelSU-Next SUSFS LKM autoload -- generated by susfs-load.sh --install.
# Runs from /data/adb/service.d (KernelSU standard late-start hook).
MOD=$m
KSUD=$KSUD
[ -e /proc/susfs_kstat ] && exit 0
[ -f "\$MOD" ] || exit 0
[ -x "\$KSUD" ] || exit 0
# Wait briefly for ksud to be ready on slow boots.
i=0
while [ \$i -lt 30 ]; do
    [ -r /proc/kallsyms ] && break
    sleep 1
    i=\$((i + 1))
done
"\$KSUD" insmod "\$MOD" >/dev/null 2>&1
exit 0
EOF
	chmod 0755 "$HOOK" 2>/dev/null || {
		echo "cannot chmod $HOOK" >&2; exit 1;
	}
	# remove the stale hook in the non-executed ksu/ data dir
	rm -f "$STALE_HOOK" 2>/dev/null
	echo "installed $HOOK (module: $m, loader: $KSUD)"
	echo "SUSFS will load on every boot. Verify: ls /proc/susfs_kstat"
}

uninstall_hook() {
	rm -f "$HOOK" "$STALE_HOOK" 2>/dev/null
	echo "removed autoload hooks"
}

case "${1:-}" in
	--install)   install_hook "$2" ;;
	--uninstall) uninstall_hook ;;
	--status)    diag ;;
	"")          load_once "" ;;
	*)           load_once "$1" ;;
esac
