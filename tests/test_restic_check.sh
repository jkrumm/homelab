#!/usr/bin/env bash
# scripts/restic-check.sh with a stub docker and curl: a failed lock listing pushes down, a
# listing with no locks pushes up. Subset mode, because bash 3.2 (the mini) rejects the empty
# argument array of weekly mode. Local only — no server, no network, no Docker.

set -uo pipefail

cd "$(dirname "$0")/.." || exit

command -v jq >/dev/null || { echo "skip: jq not installed"; exit 0; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home/.config/uptime-kuma"
echo "http://kuma.invalid/api/push/x" >"$tmp/home/.config/uptime-kuma/restic-check-subset-push-url"
cat >"$tmp/bin/docker" <<'EOF'
#!/bin/sh
case "$*" in
  *"list locks"*) [ "$LIST_RC" -eq 0 ] || echo "Fatal: unable to open repository" >&2; exit "$LIST_RC" ;;
esac
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >>"$PUSHED"
EOF
chmod +x "$tmp/bin/docker" "$tmp/bin/curl"

bad=0
check() { # name, lock listing rc, wanted rc, wanted push status
  local rc=0
  : >"$tmp/pushed"
  HOME="$tmp/home" PATH="$tmp/bin:$PATH" PUSHED="$tmp/pushed" LIST_RC="$2" \
    bash scripts/restic-check.sh subset >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" -ne "$3" ] || ! grep -qx "status=$4" "$tmp/pushed"; then
    echo "FAIL: $1: rc=$rc (want $3), pushed: $(tr '\n' ' ' <"$tmp/pushed"), output: $(cat "$tmp/out")"
    bad=1
  fi
}

check "no locks pushes up" 0 0 up
check "failed lock listing pushes down" 1 1 down

[ "$bad" -eq 0 ] && echo "ok: restic-check.sh"
exit "$bad"
