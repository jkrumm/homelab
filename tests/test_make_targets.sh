#!/usr/bin/env bash
# Makefile targets against a stub ssh that records each remote command: what pulls, what
# recreates, what a running restic refuses, and what runs after a failed Bridge CLI.
# Local only — no server, no network.

set -uo pipefail

cd "$(dirname "$0")/.." || exit

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/ssh" <<'EOF'
#!/bin/sh
for last in "$@"; do :; done
printf '%s\n' "$last" >>"$CALLS"
case "$last" in
  *"pgrep -x restic"*) exit "$RESTIC_RC" ;;
  *"proton-bridge cli"*) exit "$CLI_RC" ;;
esac
EOF
chmod +x "$tmp/ssh"

bad=0
RESTIC_RC=1
CLI_RC=0
run() { # target; sets rc
  : >"$tmp/calls"
  rc=0
  # MAKEFLAGS cleared: `make test FORCE=1` or -n must not reach the targets under test.
  MAKEFLAGS='' MAKEOVERRIDES='' PATH="$tmp:$PATH" CALLS="$tmp/calls" RESTIC_RC="$RESTIC_RC" CLI_RC="$CLI_RC" \
    make --no-print-directory "$1" >"$tmp/out" 2>&1 || rc=$?
}
fail() { echo "FAIL: $1 (rc=$rc), remote calls: $(tr '\n' '|' <"$tmp/calls")"; bad=1; }
called() { grep -qE -- "$1" "$tmp/calls"; }

run caddy-reload
called 'git pull && .*--force-recreate caddy' || fail "caddy-reload pulls, then recreates"

run restic-deploy
called 'git pull && .*--force-recreate restic-backup' || fail "restic-deploy pulls, then recreates"

run down
called 'docker compose down' || fail "down stops the stack when restic is idle"

RESTIC_RC=0
for target in down restic-deploy; do
  run "$target"
  { [ "$rc" -ne 0 ] && ! called 'docker compose'; } || fail "$target refuses while restic runs"
done
RESTIC_RC=1

CLI_RC=3
run proton-bridge-login
{ [ "$rc" -ne 0 ] && called 'up -d proton-bridge'; } || fail "a failed CLI still starts the daemon and fails the target"
CLI_RC=0
run proton-bridge-login
{ [ "$rc" -eq 0 ] && called 'up -d proton-bridge'; } || fail "login starts the daemon again"

[ "$bad" -eq 0 ] && echo "ok: make targets"
exit "$bad"
