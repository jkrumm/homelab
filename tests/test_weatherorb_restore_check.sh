#!/usr/bin/env bash
# scripts/weatherorb-archive-restore-check.sh on an archive with no manifest folder: it ends
# with its FAIL line. Stops before anything needs Docker. Local only — no server, no network.

set -uo pipefail

cd "$(dirname "$0")/.." || exit

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

rc=0
out="$(WO_ARCHIVE_DEST="$tmp/missing" bash scripts/weatherorb-archive-restore-check.sh 2>&1)" || rc=$?
if [ "$rc" -ne 1 ] || ! grep -qF 'FAIL: no manifest snapshot' <<<"$out"; then
  echo "FAIL: missing manifest folder: rc=$rc (want 1), output: $out"
  exit 1
fi
echo "ok: weatherorb-archive-restore-check.sh"
