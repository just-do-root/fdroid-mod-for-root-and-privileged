#!/system/bin/sh
# KernelSU runs this after automatic mounts. Never compete with a mount backend.
set -eu
[ "${KSU:-}" = true ] && [ -z "${KSU_LATE_LOAD:-}" ] || exit 0
cd "${0%/*}"
[ -f mode ] && [ ! -e disable ] && [ ! -e remove ] || exit 0
umask 077
exec >mount.log 2>&1
stage=$(cat mode)
case "$stage" in
  permissions|full) mv mode consumed ;;
  persistent) ;;
  *) echo 'Unknown mount mode'; exit 1 ;;
esac
B=/data/adb/ksu/bin/busybox
"$B" sync .
echo "Stage: $stage boot: $(cat /proc/sys/kernel/random/boot_id)"
[ ! -e /data/adb/metamodule ] && [ ! -L /data/adb/metamodule ] || exit 0
[ ! -e /data/adb/magisk ] || exit 0
[ "$(readlink /proc/self/ns/mnt)" = "$(readlink /proc/1/ns/mnt)" ] || exit 1
# shellcheck source=tools/magisk-module-template/mount-lib.sh
. ./mount-lib.sh
mount_extension "$stage" /system
