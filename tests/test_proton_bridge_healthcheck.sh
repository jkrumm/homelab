#!/usr/bin/env bash
# The proton-bridge HEALTHCHECK: each `pgrep -f` pattern matches its process and none matches
# the check's own command text (in the container, the shell running it is a process too). The
# patterns are tried with grep: macOS pgrep skips ancestors, so running pgrep here proves nothing.
# Local only — no server, no network, no Docker.

set -uo pipefail

cd "$(dirname "$0")/.." || exit

dir=packages/proton-bridge
cmd="$(sed -n '/^HEALTHCHECK/,/^$/p' "$dir/Dockerfile" | sed -n 's/^  CMD //p')"
[ -n "$cmd" ] || { echo "FAIL: no HEALTHCHECK CMD in $dir/Dockerfile"; exit 1; }

patterns="$(grep -oE "pgrep -f ('[^']*'|[^ >]+)" <<<"$cmd" | sed -e 's/^pgrep -f //' -e "s/'//g")"
[ -n "$patterns" ] || { echo "FAIL: no pgrep -f pattern in: $cmd"; exit 1; }

# What runs in the container: the relays as entrypoint.sh starts them, and Bridge.
processes="$(sed -n 's/^ *\(socat TCP-LISTEN.*\) &$/\1/p' "$dir/entrypoint.sh")
/data/.local/share/protonmail/bridge-v3/updates/3.0.0/bridge --noninteractive"

bad=0
while IFS= read -r p; do
  if grep -qE -- "$p" <<<"$cmd"; then echo "FAIL: '$p' matches the health check's own command text"; bad=1; fi
  grep -qE -- "$p" <<<"$processes" || { echo "FAIL: '$p' matches no process of the container"; bad=1; }
done <<<"$patterns"

for port in 143 25; do
  hits=0
  while IFS= read -r p; do
    grep -q "TCP-LISTEN:$port," <<<"$(grep -E -- "$p" <<<"$processes")" &&
      [ "$(grep -cE -- "$p" <<<"$processes")" -eq 1 ] && hits=1
  done <<<"$patterns"
  [ "$hits" -eq 1 ] || { echo "FAIL: no pattern of its own for the listener on port $port"; bad=1; }
done

[ "$bad" -eq 0 ] && echo "ok: proton-bridge health check"
exit "$bad"
