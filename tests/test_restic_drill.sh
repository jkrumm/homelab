#!/usr/bin/env bash
# The restore drill (scripts/restic-restore-check.sh) against a stub restic: the "container"
# is this shell, the "snapshot" a directory. Needs jq and sqlite3. No network, no server.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
fails=0

mkdir -p "$tmp/bin"
cat > "$tmp/bin/docker" <<'SH'
#!/usr/bin/env bash
shift 2 # exec <container>
exec "$@"
SH
cat > "$tmp/bin/restic" <<'SH'
#!/usr/bin/env bash
case "$1" in
  snapshots) echo '[{"id":"abcdef0123456789","time":"2026-12-25T03:30:00.229302717+01:00"}]' ;;
  ls) find "$SNAP$SOURCES_ROOT" -type f -exec sh -c '
        for f; do jq -cn --arg p "${f#"$SNAP"}" --argjson s "$(wc -c < "$f")" \
          "{struct_type:\"node\",type:\"file\",path:\$p,size:\$s}"; done' sh {} + ;;
  restore)
    while [ $# -gt 0 ]; do
      case "$1" in
        --target) target="$2"; shift ;;
        --include)
          if [ -e "$SNAP$2" ]; then mkdir -p "$target${2%/*}" && cp -Rp "$SNAP$2" "$target$2"; fi
          shift ;;
      esac
      shift
    done ;;
esac
SH
# GNU `stat -c %Y` for the drill, on macOS too.
cat > "$tmp/bin/stat" <<'SH'
#!/usr/bin/env bash
/usr/bin/stat -c %Y "${@: -1}" 2>/dev/null || /usr/bin/stat -f %m "${@: -1}"
SH
cat > "$tmp/bin/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PUSHES"
SH
# GNU `sha256sum`, which macOS keeps in /sbin: not on every PATH there.
cat > "$tmp/bin/sha256sum" <<'SH'
#!/usr/bin/env bash
exec shasum -a 256 "$@"
SH
chmod +x "$tmp/bin/"*

mkdir -p "$tmp/home/.config/uptime-kuma"
echo "http://kuma.invalid/api/push/x" > "$tmp/home/.config/uptime-kuma/restic-restore-drill-push-url"

sql() { sqlite3 -batch "$1" "$2" > /dev/null; }

# fresh <name>: a live tree and its snapshot, all checks green.
fresh() {
  case_dir="$tmp/$1"
  src="$case_dir/sources"
  snap="$case_dir/snap"
  dumps="$src/hermes-backup/vps-mini-postgres"
  mkdir -p "$src"/{Dokumente,Karakeep,Hoerbuecher-state/config,Buecher/calibre/library,Buecher/cwa/config,Buecher/cwa/shelfmark-config,hermes-backup/hermes,hermes-backup/iris}
  for i in 1 2 3 4 5 6 7 8 9 10; do echo "doc $i" > "$src/Dokumente/doc$i.txt"; done
  for db in Karakeep/db.db Karakeep/queue.db Hoerbuecher-state/config/absdatabase.sqlite \
    Buecher/calibre/library/metadata.db Buecher/cwa/config/app.db Buecher/cwa/config/cwa.db \
    Buecher/cwa/shelfmark-config/users.db hermes-backup/hermes/state.db hermes-backup/iris/iris-2026-12-25.db; do
    sql "$src/$db" "CREATE TABLE t (x INTEGER CHECK (x > 0)); INSERT INTO t VALUES (1);"
  done
  mkdir -p "$dumps/20261224T021500Z"
  echo dump > "$dumps/20261224T021500Z/shared.dump"
  (cd "$dumps/20261224T021500Z" && "$tmp/bin/sha256sum" shared.dump > SHA256SUMS)
  for m in Dokumente Karakeep Hoerbuecher-state/config Buecher hermes-backup; do
    echo "dev $src/$m ext4 ro 0 0"
  done > "$case_dir/mounts"
}

take_snapshot() {
  find "$src" -type f -exec touch -t 202601010000 {} + # older than the snapshot's time
  mkdir -p "$snap$src"
  cp -Rp "$src/." "$snap$src/"
}

drill() {
  : > "$case_dir/pushes"
  env PATH="$tmp/bin:$PATH" HOME="$tmp/home" SNAP="$snap" SOURCES_ROOT="$src" MOUNTS_FILE="$case_dir/mounts" \
    PUSHES="$case_dir/pushes" DRILL_SEED=test SAMPLE_PER_SOURCE=20 \
    bash "$root/scripts/restic-restore-check.sh" > "$case_dir/out" 2>&1
}

check() { # check <what> <command...>
  local what="$1"
  shift
  if "$@"; then echo "ok   $what"; else
    echo "FAIL $what"
    sed 's/^/     /' "$case_dir/out"
    fails=$((fails + 1))
  fi
}

# expect_fail <what> <text in the output>
expect_fail() {
  drill
  local rc=$?
  check "$1: non-zero" [ "$rc" -ne 0 ]
  check "$1: pushes down" grep -q "status=down" "$case_dir/pushes"
  check "$1: says why" grep -q "$2" "$case_dir/out"
}

fresh green
take_snapshot
drill
rc=$?
check "green: exit 0" [ "$rc" -eq 0 ]
check "green: pushes up" grep -q "status=up" "$case_dir/pushes"
check "green: names every source" grep -q "sources: Buecher, Dokumente, Hoerbuecher-state/config, Karakeep, hermes-backup" "$case_dir/out"

fresh missing-source
mkdir "$src/Videos"
echo "dev $src/Videos ext4 ro 0 0" >> "$case_dir/mounts"
take_snapshot
expect_fail "missing source" "holds no file of: Videos"

fresh old-dump
mv "$dumps/20261224T021500Z" "$dumps/20261222T021500Z"
take_snapshot
expect_fail "old dump" "older than the snapshot"

fresh no-dump
rm "$dumps/20261224T021500Z/SHA256SUMS"
take_snapshot
expect_fail "no complete dump" "no complete dump folder"

fresh bad-checksum
echo changed >> "$dumps/20261224T021500Z/shared.dump"
take_snapshot
expect_fail "broken checksum" "fails its SHA256SUMS"

fresh damaged-rows # quick_check answers with a result row and exit 0
sql "$src/Karakeep/db.db" "PRAGMA ignore_check_constraints=1; INSERT INTO t VALUES (-1);"
take_snapshot
expect_fail "damaged database (result rows)" "Karakeep/db.db fails quick_check"

fresh damaged-file
printf 'not a database, just bytes that are long enough to be read as a header %0100d' 0 > "$src/Karakeep/db.db"
take_snapshot
expect_fail "damaged database (unreadable)" "Karakeep/db.db fails quick_check"

fresh wal # rows only in the -wal file count: the copy is checked with it
sqlite3 -batch "$src/Karakeep/db.db" <<SQL > /dev/null
PRAGMA journal_mode=WAL;
PRAGMA wal_autocheckpoint=0;
PRAGMA ignore_check_constraints=1;
INSERT INTO t VALUES (-1);
.system cp "$src/Karakeep/db.db" "$case_dir/db.keep"
.system cp "$src/Karakeep/db.db-wal" "$case_dir/wal.keep"
SQL
cp "$case_dir/db.keep" "$src/Karakeep/db.db"
cp "$case_dir/wal.keep" "$src/Karakeep/db.db-wal"
take_snapshot
expect_fail "damage in the -wal file" "Karakeep/db.db fails quick_check"

fresh empty-database
: > "$src/Karakeep/db.db"
take_snapshot
expect_fail "empty database" "Karakeep/db.db is empty"

fresh missing-database
rm "$src/Buecher/cwa/config/app.db"
take_snapshot
expect_fail "missing database" "not in the snapshot: Buecher/cwa/config/app.db"

[ "$fails" -eq 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "restic drill: all checks passed"
