#!/usr/bin/env bash
# The archive seal (scripts/weatherorb-archive-seal.sh) with stubbed root tools.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0

mkdir -p "$tmp/bin" "$tmp/archive/past"
printf '#!/bin/sh\necho 0\n' > "$tmp/bin/id"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/mountpoint"
# lsattr -d -- <paths>: "sealed-already" carries the i flag.
cat > "$tmp/bin/lsattr" <<'SH'
#!/usr/bin/env bash
shift 2
for f; do
  case "$f" in
    *sealed-already) echo "----i---------e------- $f" ;;
    *) echo "--------------e------- $f" ;;
  esac
done
SH
cat > "$tmp/bin/chattr" <<'SH'
#!/usr/bin/env bash
shift 2 # +i --
printf '%s\n' "$@" >> "$SEALED"
SH
# The etag step needs Linux xattrs; record the list it was given.
cat > "$tmp/bin/python3" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
cp "${@: -1}" "$ETAGGED"
while IFS= read -r f; do [ -f "$f" ] || { echo "no such file: $f" >&2; exit 1; }; done < "$ETAGGED"
SH
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$PUSHED"\n' > "$tmp/bin/curl"
chmod +x "$tmp/bin/"*
echo 'http://kuma.invalid/api/push/x' > "$tmp/push-url"

check() { # check <what> <command...>
  local what="$1"
  shift
  if "$@"; then echo "ok   $what"; else
    echo "FAIL $what"
    sed 's/^/     /' "$tmp/out"
    fails=$((fails + 1))
  fi
}
seal() {
  : > "$tmp/sealed"
  : > "$tmp/pushed"
  env PATH="$tmp/bin:$PATH" SEALED="$tmp/sealed" ETAGGED="$tmp/etagged" \
    PUSHED="$tmp/pushed" WO_SEAL_PUSH_URL_FILE="$tmp/push-url" \
    WO_ARCHIVE_DEST="$tmp/archive" WO_SEAL_SETTLE_MIN=1 \
    bash "$root/scripts/weatherorb-archive-seal.sh" > "$tmp/out" 2>&1
}
old() { for f; do echo x > "$f" && touch -t 202601010000 "$f"; done; }

old "$tmp/archive/past/good-1" "$tmp/archive/past/good-2" "$tmp/archive/sealed-already"
seal
rc=$?
check "clean tree: exit 0" [ "$rc" -eq 0 ]
check "clean tree: seals the unsealed files" [ "$(wc -l < "$tmp/sealed" | tr -d ' ')" = 2 ]
check "clean tree: pushes up" grep -q "status=up" "$tmp/pushed"

old "$tmp/archive/past/with space" "$tmp/archive/past/odd(1)" "$tmp/archive/past/new
line"
seal
rc=$?
check "odd names: non-zero" [ "$rc" -ne 0 ]
check "odd names: pushes down" grep -q "status=down.*unexpected name" "$tmp/pushed"
check "odd names: the space name is reported" grep -q "not sealed: past/with space" "$tmp/out"
check "odd names: the other one is reported" grep -q "not sealed: past/odd(1)" "$tmp/out"
check "odd names: good files sealed" [ "$(sort "$tmp/sealed")" = "$(printf '%s\n' "$tmp/archive/past/good-1" "$tmp/archive/past/good-2")" ]

[ "$fails" -eq 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "weatherorb seal: all checks passed"
