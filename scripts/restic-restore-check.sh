#!/usr/bin/env bash
# Restic restore drill → Uptime Kuma heartbeat.
#
# Proves the offsite repository can be read back: restores a fixed-size sample of the
# newest snapshot FROM B2 with the append-only key (the one in the restic-backup
# container), hashes it against the live files, and pushes the result.
#
#   1. newest `homelab`-tagged snapshot, its file list (`restic ls --json`)
#   2. every mount under /sources must hold at least one file in the snapshot, else
#      the run fails and names it: an emptied folder passes the nightly push.
#   3. per source (the first path segment under /sources): SAMPLE_PER_SOURCE files,
#      chosen by a shuffle seeded with DRILL_SEED (default: today's date, so a run is
#      reproducible and the next one picks other files). Files over MAX_FILE_MIB and
#      names with glob/control characters are not candidates.
#   4. the newest complete nightly Postgres dump folder (one with SHA256SUMS) and the
#      application databases in DATABASES, each with its -wal file
#   5. restic restore of exactly those into a temp dir inside the container
#   6. sha256 of every restored file against the live file under /sources. A live file
#      that changed after the snapshot (mtime newer than the snapshot) or vanished is
#      skipped and named; any other difference fails the run.
#   7. the dump folder: `sha256sum -c SHA256SUMS`; no folder, or one more than
#      DUMP_MAX_AGE_H older than the snapshot, fails.
#   8. every database is copied to the host and `PRAGMA quick_check`ed with the host's
#      sqlite3 (the image has none). Missing from the snapshot, or any answer but
#      `ok`, fails. No skip for changed files: the restored copy is what is checked.
#   9. the temp dirs are removed, status pushed: up only if every check passed and at
#      least MIN_VERIFIED files were compared.
#
# DRILL_TAMPER=1 appends a byte to the first restored file before the compare — the
# proof that a mismatch exits non-zero and pushes status=down.
#
# Push URL: ~/.config/uptime-kuma/restic-restore-drill-push-url (chmod 600, plain file).
#
#   crontab (jkrumm):  0 12 1,15 * * /home/jkrumm/homelab/scripts/restic-restore-check.sh >> /home/jkrumm/logs/restic-restore-check.log 2>&1
set -euo pipefail

CONTAINER="${RESTIC_CONTAINER:-restic-backup}"
SAMPLE_PER_SOURCE="${SAMPLE_PER_SOURCE:-3}"
MAX_FILE_MIB="${MAX_FILE_MIB:-64}"
MIN_VERIFIED="${MIN_VERIFIED:-10}"
DRILL_SEED="${DRILL_SEED:-$(date +%Y-%m-%d)}"
SOURCES="${SOURCES_ROOT:-/sources}" # overridden by the tests only
MOUNTS_FILE="${MOUNTS_FILE:-/proc/mounts}"
DUMP_DIR="${DUMP_DIR:-$SOURCES/hermes-backup/vps-mini-postgres}"
DUMP_MAX_AGE_H="${DUMP_MAX_AGE_H:-48}"
# Paths under /sources. A `*` in the file name picks the newest match (dated names).
DATABASES=(
  "Karakeep/db.db"
  "Karakeep/queue.db"
  "Hoerbuecher-state/config/absdatabase.sqlite"
  "Buecher/calibre/library/metadata.db"
  "Buecher/cwa/config/app.db"
  "Buecher/cwa/config/cwa.db"
  "Buecher/cwa/shelfmark-config/users.db"
  "hermes-backup/hermes/state.db"
  "hermes-backup/iris/iris-*.db"
)
PUSH_FILE="${HOME}/.config/uptime-kuma/restic-restore-drill-push-url"

log() { echo "$(date -Iseconds) restic-restore-check $*"; }
dx() { docker exec "$CONTAINER" "$@"; }

heartbeat() { # heartbeat up|down <msg>
  local url
  [ -r "$PUSH_FILE" ] || { log "warning: no push URL file at $PUSH_FILE — monitor not wired"; return 0; }
  url="$(tr -d '[:space:]' < "$PUSH_FILE")"
  [ -n "$url" ] || return 0
  curl -fsS --max-time 15 --retry 3 --get --data-urlencode "status=$1" --data-urlencode "msg=$2" "$url" > /dev/null 2>&1 \
    || log "warning: heartbeat ping failed (Uptime Kuma unreachable?)"
}

work="$(mktemp -d)"
target=""
cleanup() {
  [ -z "$target" ] || dx rm -rf -- "$target" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  log "FAIL: $*"
  heartbeat down "$*"
  exit 1
}

command -v jq > /dev/null || fail "jq missing on the host"
command -v sqlite3 > /dev/null || fail "sqlite3 missing on the host"

snap_json="$(dx restic snapshots --no-lock --tag homelab --latest 1 --json)" || fail "restic snapshots failed"
snap="$(jq -r '.[-1].id // empty' <<< "$snap_json")"
[ -n "$snap" ] || fail "no homelab snapshot in the repository"
snap_time="$(jq -r '.[-1].time' <<< "$snap_json")"
# restic prints nanoseconds and an offset; jq parses it the same on every host.
snap_epoch="$(jq -rn --arg t "$snap_time" '$t
  | capture("^(?<d>[^.Z+]{19})([.][0-9]+)?(?<z>Z|(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2}))$")
  | ((.d + "Z") | fromdateiso8601)
    - (if .z == "Z" then 0
       else ((.h | tonumber) * 3600 + (.m | tonumber) * 60) * (if .s == "+" then 1 else -1 end) end)')" \
  || fail "cannot read the snapshot time $snap_time"
[ -n "$snap_epoch" ] || fail "cannot read the snapshot time $snap_time"
log "snapshot ${snap:0:8} of $snap_time, seed $DRILL_SEED"

# path<TAB>size of every regular file; one pass over the snapshot tree.
max_bytes=$((MAX_FILE_MIB * 1024 * 1024))
dx restic ls --no-lock --json "$snap" > "$work/ls.json" || fail "restic ls $snap failed"
jq -r 'select(.struct_type == "node" and .type == "file") | .path' "$work/ls.json" > "$work/files.txt"

# Every mounted source holds at least one file in the snapshot.
dx cat "$MOUNTS_FILE" > "$work/mounts" || fail "cannot read the container's mounts"
awk -v root="$SOURCES/" 'index($2, root) == 1 { print $2 }' "$work/mounts" | LC_ALL=C sort -u > "$work/sources.txt"
[ -s "$work/sources.txt" ] || fail "no source mounted under $SOURCES"
empty=""
names=""
while IFS= read -r m; do
  n="$(M="$m/" awk 'index($0, ENVIRON["M"]) == 1 { n++ } END { print n + 0 }' "$work/files.txt")"
  name="${m#"$SOURCES"/}"
  log "source $name: $n files"
  names="${names:+$names, }$name"
  [ "$n" -gt 0 ] || empty="${empty:+$empty, }$name"
done < "$work/sources.txt"
[ -z "$empty" ] || fail "snapshot ${snap:0:8} holds no file of: $empty"

jq -r --argjson max "$max_bytes" '
  select(.struct_type == "node" and .type == "file")
  | select(.size > 0 and .size <= $max)
  | select(.path | test("[][*?\\\\[:cntrl:]]") | not)
  | [.path, .size] | @tsv' "$work/ls.json" > "$work/candidates.tsv"
[ -s "$work/candidates.tsv" ] || fail "snapshot ${snap:0:8} has no candidate files"

# Seeded shuffle, SAMPLE_PER_SOURCE per /sources/<source>/.
seed_num="$(printf '%s' "$DRILL_SEED" | cksum | cut -d' ' -f1)"
awk -F'\t' -v seed="$seed_num" -v root="$SOURCES/" '
  BEGIN { srand(seed) }
  { split(substr($1, length(root) + 1), seg, "/"); print rand() "\t" seg[1] "\t" $1 }' "$work/candidates.tsv" \
  | sort -k1,1 \
  | awk -F'\t' -v per="$SAMPLE_PER_SOURCE" '{ if (n[$2]++ < per) print $3 }' > "$work/sample.txt"
sample_n="$(wc -l < "$work/sample.txt")"
log "sample: $sample_n files"

# Newest complete nightly dump folder: a timestamped directory holding SHA256SUMS.
dump="$(D="$DUMP_DIR/" awk 'index($0, ENVIRON["D"]) == 1 {
    n = split(substr($0, length(ENVIRON["D"]) + 1), p, "/")
    if (n == 2 && p[2] == "SHA256SUMS" && p[1] ~ /^[0-9]+T[0-9]+Z$/) print p[1] }' "$work/files.txt" \
  | sort | awk 'END { print }')"

# Resolve DATABASES against the snapshot; a missing one fails after the other checks.
db_paths=()
db_missing=""
for entry in "${DATABASES[@]}"; do
  p="$(D="$SOURCES/${entry%/*}/" G="${entry##*/}" awk '
    BEGIN { g = ENVIRON["G"]; gsub(/[.]/, "[.]", g); gsub(/[*]/, ".*", g) }
    index($0, ENVIRON["D"]) == 1 && substr($0, length(ENVIRON["D"]) + 1) ~ ("^" g "$")' "$work/files.txt" \
    | sort | awk 'END { print }')"
  if [ -n "$p" ]; then db_paths+=("$p"); else db_missing="${db_missing:+$db_missing, }$entry"; fi
done

target="$(dx mktemp -d /tmp/restic-drill.XXXXXX)"
include=()
while IFS= read -r p; do include+=(--include "$p"); done < "$work/sample.txt"
[ -z "$dump" ] || include+=(--include "$DUMP_DIR/$dump")
for p in ${db_paths[@]+"${db_paths[@]}"}; do include+=(--include "$p" --include "$p-wal"); done

log "restoring into $CONTAINER:$target"
dx restic restore --no-lock "$snap" --target "$target" "${include[@]}" > "$work/restore.log" 2>&1 \
  || { tail -n 5 "$work/restore.log"; fail "restic restore of ${snap:0:8} failed"; }

if [ "${DRILL_TAMPER:-0}" = "1" ]; then
  first="$(sed -n '1p' "$work/sample.txt")"
  log "DRILL_TAMPER: appending a byte to restored $first"
  dx sh -c 'printf x >> "$1"' sh "$target$first"
fi

verified=0
mismatch=0
skipped=0
while IFS= read -r p; do
  restored="$(dx sha256sum -- "$target$p" 2> /dev/null | cut -d' ' -f1)" || true
  if [ -z "$restored" ]; then
    log "MISSING after restore: $p"
    mismatch=$((mismatch + 1))
    continue
  fi
  live_mtime="$(dx stat -c %Y -- "$p" 2> /dev/null)" || live_mtime=""
  if [ -z "$live_mtime" ]; then
    log "skip (gone from the live tree since the snapshot): $p"
    skipped=$((skipped + 1))
    continue
  fi
  if [ "$live_mtime" -gt "$snap_epoch" ]; then
    log "skip (changed after the snapshot): $p"
    skipped=$((skipped + 1))
    continue
  fi
  live="$(dx sha256sum -- "$p" | cut -d' ' -f1)"
  if [ "$restored" = "$live" ]; then
    verified=$((verified + 1))
  else
    log "MISMATCH: $p restored=$restored live=$live"
    mismatch=$((mismatch + 1))
  fi
done < "$work/sample.txt"
log "files: $verified matched, $mismatch mismatched, $skipped skipped"

problems=()
[ "$mismatch" -eq 0 ] || problems+=("$mismatch sample mismatch(es)")

# Nightly Postgres dump: present, fresh against the snapshot, checksums intact.
if [ -z "$dump" ]; then
  problems+=("no complete dump folder in $DUMP_DIR")
else
  dump_epoch="$(jq -rn --arg t "$dump" '$t | strptime("%Y%m%dT%H%M%SZ") | mktime')"
  age_h=$(((snap_epoch - dump_epoch) / 3600))
  [ "$((snap_epoch - dump_epoch))" -le "$((DUMP_MAX_AGE_H * 3600))" ] \
    || problems+=("dump $dump is ${age_h} h older than the snapshot")
  if dx sh -c 'cd "$1" && grep -q "[.]dump\$" SHA256SUMS && sha256sum -c SHA256SUMS' sh "$target$DUMP_DIR/$dump" > "$work/sums.log" 2>&1; then
    log "dump $dump: SHA256SUMS ok, ${age_h} h older than the snapshot"
  else
    grep -v ': OK$' "$work/sums.log" | awk 'NR <= 5' || true
    problems+=("dump $dump fails its SHA256SUMS")
  fi
fi

# Application databases, on a copy outside the container.
[ -z "$db_missing" ] || problems+=("database(s) not in the snapshot: $db_missing")
db_ok=0
for p in ${db_paths[@]+"${db_paths[@]}"}; do
  name="${p#"$SOURCES"/}"
  rm -f "$work/db" "$work/db-wal" "$work/db-shm"
  if ! dx cat "$target$p" > "$work/db"; then
    problems+=("cannot copy the restored database $name")
    continue
  fi
  # 1 is "no -wal file"; anything else means it could not be asked.
  wal=0
  dx test -e "$target$p-wal" || wal=$?
  if [ "$wal" -gt 1 ] || { [ "$wal" -eq 0 ] && ! dx cat "$target$p-wal" > "$work/db-wal"; }; then
    problems+=("cannot copy the -wal of $name")
    continue
  fi
  # An empty file is a valid empty database: quick_check would answer ok.
  if [ ! -s "$work/db" ]; then
    problems+=("database $name is empty")
    continue
  fi
  # quick_check reports damage as result rows with exit 0: only a lone `ok` passes.
  result="$(nice -n 19 sqlite3 -batch "$work/db" 'PRAGMA quick_check;' 2>&1)" || result="sqlite3 exit $?: $result"
  if [ "$result" = "ok" ]; then
    log "database $name: quick_check ok"
    db_ok=$((db_ok + 1))
  else
    log "DATABASE BAD: $name: $(printf '%s' "$result" | awk 'NR <= 3')"
    problems+=("database $name fails quick_check")
  fi
done

[ "$verified" -ge "$MIN_VERIFIED" ] || problems+=("only $verified files compared (< $MIN_VERIFIED)")
if [ "${#problems[@]}" -gt 0 ]; then
  msg="$(printf '%s; ' "${problems[@]}")"
  fail "restore drill ${snap:0:8}: ${msg%; }"
fi

summary="${verified} files sha256-identical, dump ${dump}, ${db_ok} databases ok, sources: $names"
log "OK: snapshot ${snap:0:8}, $summary"
heartbeat up "ok ${snap:0:8} ${summary}"
