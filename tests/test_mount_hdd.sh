#!/usr/bin/env bash
# scripts/mount_hdd.sh against stub mount/mountpoint. Local only — no server, no root.

set -uo pipefail

cd "$(dirname "$0")/.." || exit

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/mountpoint" <<'EOF'
#!/usr/bin/env bash
[ -e "$STATE/mounted" ]
EOF
# MOUNT: ok (mounts), lost (fstab mounted meanwhile, exit 32), fail (nothing mounted).
cat > "$tmp/mount" <<'EOF'
#!/usr/bin/env bash
touch "$STATE/called"
[ "$MOUNT" = fail ] || touch "$STATE/mounted"
[ "$MOUNT" = ok ] || exit 32
EOF
chmod +x "$tmp/mount" "$tmp/mountpoint"

failed=0
# case: name, already mounted, mount behaviour, expect success, expect mount called
run() {
  rm -f "$tmp/mounted" "$tmp/called"
  [ "$2" = no ] || touch "$tmp/mounted"
  local ok=no called=no
  STATE="$tmp" MOUNT="$3" PATH="$tmp:$PATH" bash scripts/mount_hdd.sh && ok=yes
  [ ! -e "$tmp/called" ] || called=yes
  if [ "$ok $called" = "$4 $5" ]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 (success=$ok called=$called, want $4 $5)"
    failed=1
  fi
}

run "already mounted" yes fail yes no
run "mounts the disk" no ok yes yes
run "fstab wins the mount" no lost yes yes
run "mount fails" no fail no yes

# The script alone cannot win against the fsck of fstab's mount, so the unit waits for it.
if grep -qx 'After=mnt-hdd.mount' config/systemd/mount-hdd.service; then
  echo "PASS: unit is ordered after the fstab mount"
else
  echo "FAIL: config/systemd/mount-hdd.service lacks After=mnt-hdd.mount"
  failed=1
fi

exit "$failed"
