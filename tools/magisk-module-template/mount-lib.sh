# Sourced with set -eu from the module directory. No commands run on import.
# Use Android stat/chcon rather than KernelSU's BusyBox applet replacements.

fail() { echo "Not mounting: $*" >&2; exit 1; }

check_entry() {
  [ ! -L "$1" ] && [ "$(/system/bin/stat -c %C "$1")" = "$label" ] || fail "$1: unexpected label or link"
}

prepare_tree() {
  local base=$1 tree=$2 item dest
  check_entry "$base"
  [ -d "$base" ] || fail "missing $base"
  if grep -F " $base/" /proc/self/mountinfo >/dev/null || grep -F " $base " /proc/self/mountinfo >/dev/null; then
    fail "$base already mounted or contains mounts"
  fi
  mkdir -m 755 "$tree"
  for item in "$base"/* "$base"/.[!.]* "$base"/..?*; do
    [ ! -L "$item" ] || fail "link: $item"
    [ -e "$item" ] || continue
    dest=$tree/${item##*/}
    if [ -d "$item" ]; then mkdir "$dest"
    elif [ -f "$item" ]; then touch "$dest"
    else fail "unsupported entry: $item"; fi
  done
}

entry_count() {
  "$B" find "$1" -mindepth 1 -maxdepth 1 -print0 | "$B" tr -cd '\000' | wc -c
}

bind_stock() {
  local base=$1 tree=$2 item dest
  for item in "$base"/* "$base"/.[!.]* "$base"/..?*; do
    [ -e "$item" ] || continue
    dest=$tree/${item##*/}
    "$B" mount -o bind "$item" "$dest"
    [ "$(/system/bin/stat -c '%d:%i' "$item")" = "$(/system/bin/stat -c '%d:%i' "$dest")" ] || fail "bind mismatch: $item"
  done
  [ "$(entry_count "$tree")" -eq "$(( $(entry_count "$base") + 1 ))" ] || fail "unexpected entries: $tree"
}

before_scan() {
  [ "$(/system/bin/getprop sys.boot_completed)" != 1 ] || fail 'already booted'
  case $(/system/bin/getprop init.svc.zygote) in ''|stopped) ;; *) fail 'zygote started' ;; esac
  if pidof system_server >/dev/null; then fail 'system_server started'; fi
}

mount_extension() {
  local stage=$1 root=$2 label xml app perms priv
  label=u:object_r:system_file:s0
  xml=privapp-permissions-org.fdroid.fdroid.privileged.xml
  app=F-DroidPrivilegedExtension
  perms=$root/etc/permissions
  priv=$root/priv-app
  case "$stage" in permissions|full|persistent) ;; *) fail 'invalid stage' ;; esac
  [ ! -e "$priv/$app" ] && [ ! -e "$perms/$xml" ] || fail 'extension already present'
  "$B" sha256sum -c payload.sha256
  before_scan
  work=$PWD/.mount
  mkdir -p "$work"
  [ ! -L "$work" ] && [ "$(entry_count "$work")" -eq 0 ] || fail 'busy staging directory'
  "$B" mount -t tmpfs -o size=4m,mode=0700,nosuid,nodev tmpfs "$work"
  trap '"$B" umount -l "$work"' EXIT
  /system/bin/mount -o private none "$work"
  prepare_tree "$perms" "$work/permissions"
  cp "system/etc/permissions/$xml" "$work/permissions/"
  chmod 644 "$work/permissions/$xml"
  if [ "$stage" != permissions ]; then
    prepare_tree "$priv" "$work/priv-app"
    mkdir -m 755 "$work/priv-app/$app"
    cp "system/priv-app/$app/$app.apk" "$work/priv-app/$app/"
    chmod 644 "$work/priv-app/$app/$app.apk"
  fi
  # Label only our own tmpfs nodes, never the stock files bound below.
  /system/bin/chcon -R "$label" "$work"
  "$B" mount -o remount,ro,nosuid,nodev "$work"
  check_entry "$work/permissions"
  check_entry "$work/permissions/$xml"
  bind_stock "$perms" "$work/permissions"
  if [ "$stage" != permissions ]; then
    check_entry "$work/priv-app"
    check_entry "$work/priv-app/$app"
    check_entry "$work/priv-app/$app/$app.apk"
    cmp "system/priv-app/$app/$app.apk" "$work/priv-app/$app/$app.apk"
    bind_stock "$priv" "$work/priv-app"
  fi
  before_scan
  "$B" mount -o rbind "$work/permissions" "$perms"
  check_entry "$perms/$xml"
  cmp "system/etc/permissions/$xml" "$perms/$xml"
  echo 'Permissions published'
  if [ "$stage" != permissions ]; then
    before_scan
    "$B" mount -o rbind "$work/priv-app" "$priv"
    echo 'Extension published'
  fi
}
