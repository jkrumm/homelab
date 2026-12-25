#!/usr/bin/env bash
# weatherorb-archive-seal.sh — make every settled file in the WeatherOrb archive immutable.
# Runs as root from weatherorb-archive-seal.timer (config/systemd/, installed by setup.sh).
#
# Why: the archive is append-only (weatherorb ADR 0009) but every write-capable S3 key
# reaches it, and until 2026-10-23 an ssh pull wrote into it out-of-band too. VersityGW
# v1.9 posix honours `If-None-Match: *` only for files carrying its `user.etag` xattr, so
# a PUT onto a pulled file silently replaced it (2026-10-22, one file lost). Two layers:
#   1. a missing `user.etag` is backfilled with the file's MD5 (the single-part S3 ETag),
#      so a conditional PUT gets its proper 412;
#   2. `chattr +i` — the kernel refuses any overwrite, rename-over or unlink, whatever the
#      writer and whatever it skips. Directories stay writable so new files still land.
#
# Files are sealed once untouched for SETTLE_MIN minutes. Skipped: dot-entries at the top
# level (the retired pull's state, .sgwtmp multipart staging), INDEX.mini (the retired pull's
# last index, kept as it was), *.part.
# Deliberate deletion later needs `chattr -i` first.
#
# Every run that reaches the archive reports to a Kuma push monitor (WeatherOrb Archive
# Seal - Push): down when it fails, an odd name included, up otherwise. The push URL is a
# chmod-600 file; an unmounted disk pushes nothing, so the monitor goes down on silence.
set -euo pipefail

DEST="${WO_ARCHIVE_DEST:-/mnt/hdd/weatherorb-archive}"
SETTLE_MIN="${WO_SEAL_SETTLE_MIN:-10}"
RELPATH_RE='^[A-Za-z0-9._/-]+$'
# An absolute path: the unit runs as root, the URL files live in jkrumm's home.
PUSH_URL_FILE="${WO_SEAL_PUSH_URL_FILE:-/home/jkrumm/.config/uptime-kuma/weatherorb-seal-push-url}"

heartbeat() { # heartbeat up|down <msg>; never fails the run
  local url
  [ -r "$PUSH_URL_FILE" ] || { echo "no push URL file at $PUSH_URL_FILE — monitor not wired" >&2; return 0; }
  url="$(tr -d '[:space:]' < "$PUSH_URL_FILE")"
  [ -n "$url" ] || return 0
  curl -fsS --max-time 15 --retry 3 --get --data-urlencode "status=$1" --data-urlencode "msg=$2" \
    --url "$url" > /dev/null || echo "heartbeat ping failed" >&2
}

[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
# Unmounted HDD: nothing to seal (the bare mountpoint is locked by hdd-mountpoint-guard.sh).
mountpoint -q /mnt/hdd || { echo "/mnt/hdd not mounted — skipping"; exit 0; }
[ -d "$DEST" ] || { echo "no $DEST — skipping"; exit 0; }

all="$(mktemp)"
todo="$(mktemp)"
odd=0
on_exit() {
  local rc=$?
  rm -f "$all" "$todo"
  if [ "$rc" -eq 0 ]; then heartbeat up "sealed"
  elif [ "$odd" -gt 0 ]; then heartbeat down "$odd file(s) with an unexpected name left unsealed"
  else heartbeat down "seal failed, exit $rc"
  fi
}
trap on_exit EXIT

# The archive's relpath charset is RELPATH_RE. A name outside it is reported and left
# unsealed, checked before lsattr so a newline in a name cannot split a line there.
# Every other file is sealed, then the run exits non-zero.
find "$DEST" -mindepth 1 \( -path "$DEST/.*" -o -path "$DEST/INDEX.mini*" \) -prune \
  -o -type f ! -name '*.part' -mmin "+$SETTLE_MIN" -print0 > "$all"
while IFS= read -r -d '' f; do
  rel="${f#"$DEST"/}"
  if [[ "$rel" =~ $RELPATH_RE ]]; then
    printf '%s\0' "$f"
  else
    echo "unexpected name, not sealed: ${rel:0:80}" >&2
    odd=$((odd + 1))
  fi
done < "$all" > "$todo"

# lsattr prints "<flags> <path>": keep the whole path of every file without the i flag.
xargs -0 -r lsattr -d -- < "$todo" | awk '$1 !~ /i/ { sub(/^[^ ]+ +/, ""); print }' > "$all"
mv "$all" "$todo"

finish() {
  [ "$odd" -eq 0 ] || { echo "$odd file(s) with an unexpected name left unsealed" >&2; exit 1; }
  exit 0
}

n="$(wc -l < "$todo" | tr -d ' ')"
[ "$n" -gt 0 ] || { echo "nothing to seal"; finish; }

python3 -I - "$todo" <<'PY'
import hashlib, os, sys
backfilled = 0
for path in open(sys.argv[1]).read().split("\n"):
    if not path or "user.etag" in os.listxattr(path):
        continue
    h = hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    os.setxattr(path, "user.etag", f'"{h.hexdigest()}"'.encode())
    backfilled += 1
print(f"etag backfilled on {backfilled} files")
PY

tr '\n' '\0' < "$todo" | xargs -0 -r chattr +i --
echo "sealed $n files"
finish
