#!/usr/bin/env bash
# Decision table of the watchdog's failure analysis. The script is sourced (no side
# effects, no root); every effect (docker, reboot, notify, state) is a recording
# stub, so each case asserts which rungs of the ladder were taken. The internal
# monitor and the Kuma heartbeat run for real against a stubbed `curl`.
# The sequence tests at the end run the whole script, main included, once per watchdog run
# in a child bash that keeps its own `set -e`: this shell runs `set +e` and cannot see an exit.
# Local only — no server, no network, no root.

set -uo pipefail

cd "$(dirname "$0")/.." || exit

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export WATCHDOG_STATE_DIR="$TMP/state"
mkdir -p "$WATCHDOG_STATE_DIR"

# shellcheck source=../scripts/homelab_watchdog.sh
source scripts/homelab_watchdog.sh
set +e

# The two functions exercised for real; the stubs below must not shadow them.
REAL_FUNCS="$(declare -f check_internal_monitor send_uptime_kuma_heartbeat)"

_CREDENTIALS_OK=true
_NTFY_BASE_URL="http://ntfy.test"

CALLS=""
STATE=0
URLS=""
CURL_BODY=""

rec() { CALLS+="$1 "; }
log() { :; }
log_quiet() { :; }
notify() { rec notify; }
sleep() { :; }
set_state() { STATE="$1"; rec "state=$1"; }
get_current_state() { echo "$STATE"; }
restart_docker_services() { rec docker_restart; return "${DOCKER_RESTART_RC:-0}"; }
restart_network_interface() { rec nic; return 1; }
force_docker_cleanup() { rec cleanup; return 1; }
reboot_system() { rec reboot; return 1; }
check_mount_integrity() { return 0; }
check_internet_connectivity() { [[ "${INTERNET:-1}" == 1 ]]; }
check_external_monitor() { [[ "${EXTERNAL:-1}" == 1 ]]; }
check_internal_monitor() { [[ "${INTERNAL:-1}" == 1 ]]; }
check_docker_health() { [[ "${DOCKER_OK:-1}" == 1 ]]; }
docker() { rec "docker:$*"; }
systemctl() { :; }
timeout() { shift; "$@"; }
restic_running() { [[ "${RESTIC:-0}" == 1 ]]; }
curl() {
  # The push URL holds a token, so it must arrive in a config file and never in argv
  while (($#)); do
    [[ "$1" == "-K" ]] && URLS+="$(cat "$2") "
    shift
  done
  [[ -n "$CURL_BODY" ]] && printf '%s' "$CURL_BODY"
  return 0
}

fail=0
# scenario <name> <state> <must-contain...> -- <must-not-contain...>
# Scenario inputs come from INTERNET/EXTERNAL/INTERNAL/DOCKER_OK in the environment.
expect() {
  local name="$1" state="$2"; shift 2
  local want=() avoid=() seen_sep=0 w
  for w in "$@"; do
    if [[ "$w" == "--" ]]; then seen_sep=1; continue; fi
    if ((seen_sep)); then avoid+=("$w"); else want+=("$w"); fi
  done
  CALLS=""; STATE="$state"
  analyze_failure_and_recover >/dev/null 2>&1
  local ok=1
  for w in ${want[@]+"${want[@]}"}; do [[ " $CALLS" == *" $w "* ]] || ok=0; done
  for w in ${avoid[@]+"${avoid[@]}"}; do [[ " $CALLS" == *" $w "* ]] && ok=0; done
  if ((ok)); then echo "ok: $name"; else echo "FAIL: $name (calls: $CALLS)"; fail=1; fi
}

# External-only failure: restart the access path once, then hold quietly at state 0
for st in 0 1 2 3 4; do
  rm -f "$EXTERNAL_HOLD_FILE"
  EXTERNAL=0 expect "external-only state $st restarts cloudflared+caddy" "$st" \
    "docker:restart cloudflared caddy" -- nic cleanup reboot docker_restart
  [[ "$STATE" == 0 ]] || { echo "FAIL: external-only left state $STATE, want 0"; fail=1; }
  EXTERNAL=0 expect "external-only on hold resets state $st, no host action" "$st" \
    -- "docker:restart cloudflared caddy" nic cleanup reboot docker_restart
  [[ "$STATE" == 0 ]] || { echo "FAIL: external-only hold left state $STATE, want 0"; fail=1; }
done
EXTERNAL=0 expect "external-only on hold at state 0 is silent" 0 -- notify "state=0" "docker:restart cloudflared caddy"
rm -f "$EXTERNAL_HOLD_FILE"

# Internal-only failure: Docker restart -> cleanup -> reboot, never the NIC
INTERNAL=0 expect "internal-only state 0 restarts docker" 0 docker_restart -- nic cleanup reboot
INTERNAL=0 DOCKER_RESTART_RC=1 expect "internal-only failed restart skips the NIC" 0 docker_restart "state=3" -- nic cleanup reboot
INTERNAL=0 expect "internal-only state 2 cleans up" 2 cleanup -- nic reboot
INTERNAL=0 expect "internal-only state 3 cleans up" 3 cleanup -- nic reboot
INTERNAL=0 expect "internal-only state 4 reboots" 4 reboot -- nic cleanup

# Docker down
DOCKER_OK=0 expect "docker down state 3 cleans up" 3 cleanup -- nic reboot
DOCKER_OK=0 expect "docker down state 0 restarts docker" 0 docker_restart -- cleanup reboot nic
DOCKER_OK=0 expect "docker down state 2 (after an internet loss) restarts docker, no reboot" 2 docker_restart -- cleanup reboot nic

# Internet down: NIC rung at 2, reboot at 3 (unchanged)
INTERNET=0 expect "internet down state 2 restarts the NIC" 2 nic -- reboot cleanup
INTERNET=0 expect "internet down state 3 reboots" 3 reboot -- cleanup

# Every return code of the HDD repair: what is flagged, what climbs, what only holds. Never
# the reboot.
check_mount_integrity() { return 1; }
attempt_mount_recovery() { rec mount_recovery; return "$MOUNT_RC"; }
hdd_fstab_device() { echo /dev/mapper/test; }
mount_case() { # mount_case <rc> <state-in> <state-out> <flagged 0|1>
  rm -f "$MANUAL_INTERVENTION_FLAG"
  MOUNT_RC="$1" expect "mount repair rc $1 at state $2 touches no Docker or host" "$2" \
    mount_recovery -- reboot cleanup docker_restart nic
  local flagged=0
  [[ -f "$MANUAL_INTERVENTION_FLAG" ]] && flagged=1
  [[ "$STATE" == "$3" && "$flagged" == "$4" ]] ||
    { echo "FAIL: mount rc $1 at state $2 left state $STATE flagged=$flagged, want $3 $4"; fail=1; }
}
mount_case 0 2 0 0
mount_case 1 0 0 1
mount_case 2 0 0 1
mount_case 3 1 1 0
mount_case 4 0 0 1
mount_case 5 0 1 0
mount_case 5 1 2 0
mount_case 5 2 2 1
rm -f "$MANUAL_INTERVENTION_FLAG"
check_mount_integrity() { return 0; }

# restic running: every step that would kill it waits, the state stays as it was
hold_case() { # hold_case <name> <state>
  rm -f "$BACKUP_HOLD_FILE"
  RESTIC=1 expect "$1 is held for restic" "$2" -- docker_restart cleanup reboot "state=3" "state=4"
  [[ "$STATE" == "$2" ]] || { echo "FAIL: $1 held left state $STATE, want $2"; fail=1; }
}
DOCKER_OK=0 hold_case "docker restart" 0
DOCKER_OK=0 hold_case "deep cleanup" 3
DOCKER_OK=0 hold_case "reboot after docker" 4
INTERNAL=0 hold_case "internal-only restart" 0
INTERNAL=0 hold_case "internal-only cleanup" 2
INTERNAL=0 hold_case "internal-only reboot" 4
INTERNET=0 hold_case "network reboot" 3
INTERNAL=0 EXTERNAL=0 DOCKER_OK=0 hold_case "multi-system reboot" 3

rm -f "$BACKUP_HOLD_FILE"
for ((i = 1; i <= BACKUP_HOLD_MAX_RUNS; i++)); do
  RESTIC=1 DOCKER_OK=0 expect "hold run $i of $BACKUP_HOLD_MAX_RUNS" 0 -- docker_restart
done
RESTIC=1 DOCKER_OK=0 expect "the hold ends and the step runs" 0 docker_restart
DOCKER_OK=0 expect "an idle restic holds nothing" 0 docker_restart
[[ ! -e "$BACKUP_HOLD_FILE" ]] || { echo "FAIL: hold counter survived an idle restic"; fail=1; }

# Internal monitor: maintenance and incidents are informational, an invalid response is down
KUMA_OK='{"config":{},"incidents":[{"id":1}],"maintenanceList":[{"id":2}]}'
# A DOWN child monitor in the heartbeat list is informational only
KUMA_DOWN_CHILD='{"config":{},"incidents":[],"maintenanceList":[],"heartbeatList":{"7":[{"status":1},{"status":0}],"8":[{"status":1}]}}'
eval "$REAL_FUNCS"

CURL_BODY="$KUMA_OK"
if check_internal_monitor false; then echo "ok: incidents + maintenance do not fail the internal check"
else echo "FAIL: incidents + maintenance failed the internal check"; fail=1; fi

CURL_BODY="$KUMA_DOWN_CHILD"
if check_internal_monitor false; then echo "ok: a DOWN child monitor does not fail the internal check"
else echo "FAIL: a DOWN child monitor failed the internal check"; fail=1; fi

CURL_BODY='{"incidents":[]}'
if check_internal_monitor false; then echo "FAIL: response without config passed"; fail=1
else echo "ok: invalid response fails the internal check"; fi

CURL_BODY=""
if check_internal_monitor false; then echo "FAIL: empty response passed"; fail=1
else echo "ok: unreachable Kuma fails the internal check"; fi

# Heartbeat: down on the manual flag or state >= 3, up otherwise
_CRED_UPTIME_KUMA="tok"
CURL_BODY=""
heartbeat() {
  URLS=""; STATE="$1"
  send_uptime_kuma_heartbeat
}
for st in 0 1 2; do
  rm -f "$MANUAL_INTERVENTION_FLAG"; heartbeat "$st"
  [[ "$URLS" == *"status=up"* ]] && echo "ok: heartbeat up at state $st" || { echo "FAIL: heartbeat at state $st: $URLS"; fail=1; }
done
for st in 3 4; do
  rm -f "$MANUAL_INTERVENTION_FLAG"; heartbeat "$st"
  [[ "$URLS" == *"status=down"* ]] && echo "ok: heartbeat down at state $st" || { echo "FAIL: heartbeat at state $st: $URLS"; fail=1; }
done
touch "$MANUAL_INTERVENTION_FLAG"; heartbeat 0
[[ "$URLS" == *"status=down"* ]] && echo "ok: heartbeat down on manual flag" || { echo "FAIL: heartbeat with flag: $URLS"; fail=1; }

# --------------------------------------------------
# Sequences: whole runs in a child bash
# --------------------------------------------------
# World: one file per fact, 1 = fine, 0 = down, hang = never answers. `op` also knows "spent":
# whoami works, reads fail.
W="$TMP/world"
mkdir -p "$W"
cat > "$TMP/child.sh" <<'CHILD'
source scripts/homelab_watchdog.sh

is() { [[ "$(cat "$W/$1")" == "$2" ]]; }
call() { echo "$*" >> "$W/calls"; }

init_runtime() { touch "$QUEUE_FILE"; }
log() { echo "$1" >> "$W/log"; }
log_quiet() { log "$1"; }
# The fake clock: patience budgets are measured with SECONDS
sleep() { SECONDS=$((SECONDS + $1)); echo "$1" >> "$W/slept"; }
cd() { :; }
sync() { :; }
reboot() { call reboot; }
ip() { if [[ "$1" == route ]]; then echo "default via 192.0.2.1 dev eth0"; else call "ip $*"; fi; }
ping() { is internet 1; }
nslookup() { is internet 1; }

# A hanging command returns only under `timeout`; without one the run dies here
hang_guard() {
  is "$1" hang || return 0
  call "UNBOUNDED $1"
  exit 99
}
timeout() {
  [[ "$*" != *vpn-cycle* ]] || call "vpn-cycle-timeout $1"
  shift
  if [[ "$1 $2" == "docker ps" ]] && is docker hang; then return 124; fi
  if [[ "$1" == tailscale || "$1" == op ]] && is "$1" hang; then return 124; fi
  "$@"
}
tailscale() { hang_guard tailscale; is tailscale 1; }
# The host's pgrep answers for restic: 1 running, 0 none, "hang" the 124 of a probe that timed out
pgrep() {
  ! is restic hang || return 124
  is restic 1
}
op() {
  hang_guard op
  case "$1" in
    whoami) ! is op 0 ;;
    read) is op 1 && echo "secret-$(basename "$2")" ;;
    run) is op 1 || return 1; while [[ "$1" != "--" ]]; do shift; done; shift; "$@" ;;
  esac
}
systemctl() {
  if [[ "$1" == is-active ]]; then
    [[ "$3" != tailscaled ]] || ! is tailscale 0
    return
  fi
  call "systemctl $*"
}
docker() {
  # The watchdog does not ask Docker for restic: a docker exec that never answers must hold nothing
  if [[ "$1" == exec ]]; then return 124; fi
  if [[ "$1" == inspect && "${*: -1}" == gluetun ]]; then cat "$W/gluetun"; return; fi
  if [[ "$1" == inspect && "${*: -1}" == qbittorrent ]]; then cat "$W/qbittorrent"; return; fi
  if [[ "$1" == inspect ]]; then cat "$W/containers"; return; fi
  if [[ "$1" == ps ]]; then
    # Without a limit the call never returns: end the whole run, also from inside a pipeline
    if is docker hang; then call "UNBOUNDED docker ps"; kill "$$"; exit 99; fi
    if [[ "$2" == -q || "$2" == -aq ]]; then echo c0ffee; elif is docker 1; then echo "${3#name=}"; fi
    return 0
  fi
  call "docker $*"
}
curl() {
  local argv="$*" headers="" url="${*: -1}"
  echo "$argv" >> "$W/argv"
  while (($#)); do
    case "$1" in
      -K) url="$(cat "$2")" ;;
      -H) [[ "$2" != @* ]] || headers+="$(cat "${2#@}")" ;;
    esac
    shift
  done
  case "$url" in
    *betterstack*)
      call external_check
      [[ "$headers" == "Authorization: Bearer secret-BETTERSTACK_TOKEN" ]] || return 1
      is internet 1 || return 1
      if is external 1; then echo '{"data":{"attributes":{"status":"up"}}}'; else echo '{"data":{"attributes":{"status":"down"}}}'; fi ;;
    *api/push/secret-PUSH_TOKEN*) call heartbeat ;;
    *status-page*) is docker 1 && echo '{"config":{}}' ;;
    *ntfy.test*) call flush ;;
  esac
}

# The real HDD functions, for the runs that start with `use_real`
REAL="$(declare -f attempt_mount_recovery hdd_start_docker_if_safe docker_restart_allowed)"
use_real() { eval "$REAL"; }
mountpoint() { is disk 1; }
lsusb() { echo "2109:0715 VIA Labs SATA"; }
mount() { call "mount $*"; is mountable 1 && echo 1 > "$W/disk"; }
umount() { call "umount $*"; }
hdd_mapping_stale() { return 1; }
hdd_luks_device() { echo /dev/luks-test; }
hdd_luks_present() { return 0; }
cryptsetup() { [[ "$1" == isLuks ]] || call "cryptsetup $*"; }
cryptdisks_start() { call "cryptdisks_start $*"; }
e2fsck() { return "$(cat "$W/fsck")"; }
smartctl() { :; }
lsblk() { echo sdz; }
chattr() { call "chattr $*"; }
lsattr() { if is immutable 1; then echo "----i---- x"; else echo "--------- x"; fi; }

check_mount_integrity() { is disk 1; }
attempt_mount_recovery() { call mount_recovery; return 5; }
hdd_start_docker_if_safe() { :; }
docker_restart_allowed() { :; }
eval "real_$(declare -f load_credentials)"
load_credentials() { real_load_credentials; _NTFY_BASE_URL="http://ntfy.test"; }

"$@"
CHILD

world() { local kv; for kv in "$@"; do echo "${kv#*=}" > "$W/${kv%%=*}"; done; }
fresh() {
  rm -rf "${WATCHDOG_STATE_DIR:?}"/*
  world op=1 disk=1 docker=1 internet=1 external=1 tailscale=1 restic=0 mountable=1 fsck=0 immutable=1 gluetun="exited unhealthy" qbittorrent=running vpnrc=0
  : > "$W/containers"
}
echo "/dev/null /mnt/hdd ext4 noauto 0 2" > "$TMP/fstab"
printf '#!/usr/bin/env bash\necho "vpn-cycle $*" >> "$W/calls"\nexit "$(cat "$W/vpnrc")"\n' > "$TMP/vpn-cycle.sh"
chmod +x "$TMP/vpn-cycle.sh"
VPN_CYCLE="$TMP/no-vpn-cycle.sh"
RC=0
# One watchdog run (or one function of it); what it did is in calls, log, argv and slept
run() {
  rm -f "$W/calls" "$W/log" "$W/argv" "$W/slept"
  touch "$W/calls" "$W/log" "$W/argv" "$W/slept"
  W="$W" WATCHDOG_VPN_CYCLE="$VPN_CYCLE" WATCHDOG_HWMON_ROOT="$TMP/no-hwmon" WATCHDOG_FSTAB="$TMP/fstab" WATCHDOG_LOG_FILE="$TMP/watchdog.log" bash "$TMP/child.sh" "${@:-main}" >/dev/null 2>"$W/stderr"
  RC=$?
}
state_is() { [[ "$(cat "$WATCHDOG_STATE_DIR/state" 2>/dev/null || echo 0)" == "$1" ]]; }
called() { grep -qF -- "$1" "$W/calls"; }
logged() { grep -qF -- "$1" "$W/log"; }
count() { grep -cF -- "$1" "$W/calls"; }
slept() { awk '{s += $1} END {print s + 0}' "$W/slept"; }
queued() { [[ -s "$WATCHDOG_STATE_DIR/notification_queue" ]]; }
check() {
  local name="$1"; shift
  if "$@"; then echo "ok: $name"; else echo "FAIL: $name"; sed 's/^/    /' "$W/calls" "$W/log" "$W/stderr"; fail=1; fi
}
not() { ! "$@"; }
ended() { [[ "$RC" == 0 ]] && logged "session ended"; }

# Healthy run: all credentials arrive, none of them in argv
fresh; run
check "healthy run ends" ended
check "healthy run logs it" logged "All systems healthy"
check "healthy run sends the heartbeat" called heartbeat
check "no secret in curl's argv" not grep -q secret- "$W/argv"

# No credentials, disk gone: the run goes on to the disk repair
for op in 0 spent hang; do
  fresh; world op="$op" disk=0; run
  check "op=$op, disk gone: run ends" ended
  check "op=$op, disk gone: repair runs" called mount_recovery
  check "op=$op, disk gone: no heartbeat" not called heartbeat
  check "op=$op, disk gone: no flush" not called flush
done

# No credentials, box healthy: the external monitor is unknown, not down
fresh; world op=0 external=0; echo 2 > "$WATCHDOG_STATE_DIR/state"; run
check "op down, box healthy: no repair" not called "docker restart"
check "op down, box healthy: state back to 0" state_is 0
check "op down, box healthy: notification stays queued" queued

# No credentials, Docker down over three runs, then credentials return
fresh; world op=0 docker=0 external=0
restarts=0
for i in 1 2 3; do
  run
  restarts=$((restarts + $(count "systemctl restart docker")))
  check "op down, Docker down, run $i: ends" ended
  check "op down, Docker down, run $i: state 3" state_is 3
  for bad in "docker stop" "systemctl stop" "docker compose" reboot; do
    check "op down, Docker down, run $i: no $bad" not called "$bad"
  done
done
check "op down, Docker down: one daemon restart" test "$restarts" = 1
world op=1; run
check "credentials back: compose runs" called "docker compose up -d"
check "credentials back: no reboot" not called reboot

# The same with the internet gone, the usual reason for missing credentials
fresh; world op=0 internet=0 external=0
for i in 1 2 3 4; do run; done
check "op and internet down: holds at 3" state_is 3
check "op and internet down: no reboot" not called reboot
world op=1 docker=0; run
check "op back, internet still down: starts with the wait" logged "Waiting for internet to recover naturally"
check "op back, internet still down: no reboot" not called reboot

# A state 4 reached with credentials does not reboot without them
fresh; world op=0 docker=0; echo 4 > "$WATCHDOG_STATE_DIR/state"; run
check "op down at state 4: no reboot" not called reboot
check "op down at state 4: state 3" state_is 3
for f in reboot_system force_docker_cleanup restore_vpn_stack; do
  fresh; run "$f"
  check "$f without credentials does nothing" test ! -s "$W/calls"
  check "$f without credentials says so" logged "No credentials"
done

# The deep cleanup leaves container stops to the daemon
fresh; world docker=0; echo 3 > "$WATCHDOG_STATE_DIR/state"; run
check "deep cleanup calls compose" called "docker compose up -d"
check "deep cleanup stops no container by hand" not called "docker stop"

# Tailscale is the only way in: restarted although the disk is gone, before the disk repair
for ts in 0 hang; do
  fresh; world tailscale="$ts" disk=0; run
  check "tailscale=$ts, disk gone: run ends" ended
  check "tailscale=$ts, disk gone: tailscaled first, then the disk" \
    test "$(grep -E 'tailscaled|mount_recovery' "$W/calls" | paste -sd, -)" = "systemctl restart tailscaled,mount_recovery"
done

# External monitor down throughout: the second internet loss starts at the first rung again
fresh; world external=0 internet=0; run
check "first internet loss waits" logged "Waiting for internet to recover naturally"
check "first internet loss leaves state 2" state_is 2
world internet=1; run
check "internet back, external still down: state 0" state_is 0
world internet=0; run
check "second internet loss waits" logged "Waiting for internet to recover naturally"
check "second internet loss leaves the NIC alone" not called "ip link"

# The hold: one restart per external-only failure, a healthy run ends it
fresh; world external=0
run; check "external-only: one restart" test "$(count "docker restart cloudflared caddy")" = 1
run; check "external-only on hold: no restart" not called "docker restart"
world external=1; run
check "healthy run removes the hold" test ! -e "$WATCHDOG_STATE_DIR/external_monitor_hold"
world external=0
run; check "external-only again: one restart" test "$(count "docker restart cloudflared caddy")" = 1
run; check "external-only again on hold: no restart" not called "docker restart"

# verify_recovery: one patience budget, and none when the box itself is not healthy
verify() { run eval 'load_credentials; verify_recovery'; }
fresh; world external=0; verify
check "verify: the box counts, not the external monitor" test "$RC" = 0
check "verify: patience under 700 s ($(slept) s)" test "$(slept)" -lt 700
check "verify: patience is used" test "$(slept)" -ge 300
fresh; world external=0 docker=0; verify
check "verify: Docker down fails" test "$RC" = 1
check "verify: Docker down asks no external monitor" not called external_check
check "verify: Docker down is quick ($(slept) s)" test "$(slept)" -lt 300

# A plain remount with Docker running: only the containers with a mount on the HDD
containers() {
  cat > "$W/containers" <<'LIST'
/samba|unless-stopped|/mnt/hdd
/karakeep|unless-stopped|/var/lib/docker/volumes/x|/mnt/hdd/karakeep/data
/jellyfin-like|always|/mnt/hdd/Filme/Movies
/restic-backup|unless-stopped|/mnt/hdd/backups|/home/jkrumm/ssd
/torrent-like|no|/mnt/hdd/transmission
/caddy|unless-stopped|/home/jkrumm/homelab/Caddyfile
/lookalike|unless-stopped|/mnt/hddx/data
LIST
}
remount() { run eval 'use_real; load_credentials; attempt_mount_recovery'; }
restarted() { grep -x 'docker restart .*' "$W/calls" | awk '{print $3}' | paste -sd, -; }
fresh; containers; world disk=0; remount
check "remount, Docker up: succeeds" test "$RC" = 0
check "remount restarts exactly the HDD containers" test "$(restarted)" = "samba,karakeep,jellyfin-like,restic-backup"
check "remount leaves Docker running" not grep -qE 'systemctl (stop|restart|start) docker' "$W/calls"
check "remount runs no compose up" not called "compose up"
check "remount restores the VPN stack" logged "vpn-cycle.sh not found"

# restic running during the remount: the backup container waits for a later run
fresh; containers; world disk=0 restic=1; remount
check "remount during restic: backup container left alone" test "$(restarted)" = "samba,karakeep,jellyfin-like"
check "remount during restic: restart noted" test -e "$WATCHDOG_STATE_DIR/backup_restart_pending"
run
check "restic still running: no restart" not called "docker restart restic-backup"
world restic=0; run
check "restic done: backup container restarted" called "docker restart restic-backup"
check "restic done: note cleared" test ! -e "$WATCHDOG_STATE_DIR/backup_restart_pending"

# Return codes of the real reopen (mount fails, so the remount falls through to it)
reopen() { run eval 'use_real; load_credentials; reopen_encrypted_hdd'; }
fresh; world disk=0; reopen
check "reopen healed: rc 0" test "$RC" = 0
fresh; world disk=0 fsck=4; reopen
check "reopen, fsck refuses: rc 2" test "$RC" = 2
check "reopen, fsck refuses: marker set" test -e "$WATCHDOG_STATE_DIR/hdd_fsck_needs_human"
fresh; world disk=0; date +%s > "$WATCHDOG_STATE_DIR/hdd_reopen_attempted"; reopen
check "reopen in cooldown: rc 3" test "$RC" = 3
fresh; world disk=0 mountable=0 immutable=0; run eval 'use_real; load_credentials; hdd_safe_for_docker() { return 1; }; systemctl() { [[ "$1" != is-active ]]; }; reopen_encrypted_hdd'
check "reopen with an unsafe mountpoint: rc 4" test "$RC" = 4
fresh; world disk=0 mountable=0; reopen
check "reopen, mount fails: rc 5" test "$RC" = 5

# Restart guard: an unlocked bare mountpoint refuses the restart and flags
guard() { run eval 'use_real; load_credentials; docker_restart_allowed'; }
fresh; guard
check "guard: a mounted disk allows the restart" test "$RC" = 0
fresh; world disk=0 immutable=1; guard
check "guard: an immutable empty mountpoint allows it" test "$RC" = 0
fresh; world disk=0 immutable=0; guard
check "guard: an unlockable mountpoint refuses" test "$RC" = 1
check "guard: refusal flags" test -e "$WATCHDOG_STATE_DIR/manual_intervention_required"

# Reboot limit
today="$(date +%Y-%m-%d)"
fresh; echo "$today:2" > "$WATCHDOG_STATE_DIR/reboot_tracker"; run eval 'load_credentials; reboot_system'
check "under the limit: reboots" called reboot
fresh; echo "$today:3" > "$WATCHDOG_STATE_DIR/reboot_tracker"; run eval 'load_credentials; reboot_system'
check "at the limit: no reboot" not called reboot
check "at the limit: flagged" test -e "$WATCHDOG_STATE_DIR/manual_intervention_required"

# Flagged branch
flag="$WATCHDOG_STATE_DIR/manual_intervention_required"
fresh; touch "$flag"; run
check "flagged and healthy: cleared" test ! -e "$flag"
fresh; touch "$flag"; world docker=0; run
check "flagged and unhealthy: stays" test -e "$flag"
check "flagged and unhealthy: no repair of Docker" not grep -qE 'systemctl (stop|restart) docker' "$W/calls"
check "flagged and unhealthy: heartbeat" called heartbeat
fresh; containers; touch "$flag"; world disk=0; run eval 'use_real; main'
check "flagged, disk back: cleared" test ! -e "$flag"
check "flagged, disk back: HDD containers restarted" called "docker restart samba"

# A Docker that answers nothing must not stop the run
fresh; world docker=hang; run
check "docker ps hangs: run ends" ended
check "docker ps hangs: Docker restarted in the first run" called "systemctl restart docker"
check "docker ps hangs: no call without a limit" not called UNBOUNDED

# A held step in a whole run: nothing restarts, the state stays
fresh; world docker=0 restic=1; echo 3 > "$WATCHDOG_STATE_DIR/state"; run
check "held cleanup: run ends" ended
check "held cleanup: Docker untouched" not grep -qE 'systemctl (stop|restart) docker' "$W/calls"
check "held cleanup: state stays 3" state_is 3

# restic is asked on the host: a Docker whose exec never answers holds nothing when no restic runs
fresh; world docker=0 restic=0; run
check "exec hangs, no restic on the host: Docker restarted in the first run" called "systemctl restart docker"
fresh; world docker=0 restic=1; run
check "restic on the host: Docker untouched" not grep -qE 'systemctl (stop|restart) docker' "$W/calls"
check "restic on the host: state stays 0" state_is 0

# A host probe that does not answer is not an idle backup
fresh; world docker=0 restic=hang; run
check "restic probe times out: Docker untouched" not grep -qE 'systemctl (stop|restart) docker' "$W/calls"
check "restic probe times out: state stays 0" state_is 0

# A skipped VPN restore is made up for, once, by the first run with credentials
VPN_CYCLE="$TMP/vpn-cycle.sh"
fresh; world op=0 docker=0; run
check "op and Docker down: no vpn-cycle" not called vpn-cycle
world op=1 docker=1; run
check "both back: vpn-cycle once, without a build" test "$(grep '^vpn-cycle ' "$W/calls")" = "vpn-cycle --no-build"
check "both back: vpn-cycle gets 900 s" called "vpn-cycle-timeout 900"
run
check "the run after: no vpn-cycle" not called vpn-cycle
fresh; world op=0 docker=0; run
world op=1; run
check "credentials back, Docker still down: one vpn-cycle" test "$(count "vpn-cycle --no-build")" -le 1
world docker=1; run; run
check "then Docker back: no second vpn-cycle" not called vpn-cycle
fresh; world op=0 docker=0; run
world op=1 docker=1 gluetun="running healthy"; run
check "gluetun already healthy: no vpn-cycle" not called vpn-cycle
fresh; world op=0 docker=0; run
world op=1 docker=1 disk=0; run
check "disk gone: the VPN restore waits" not called vpn-cycle
world disk=1; run
check "disk back: the VPN restore runs" called "vpn-cycle --no-build"

# A daemon restart that fails without credentials leaves the restore noted
fresh; world op=0 docker=0
run eval 'systemctl() { [[ "$1" == is-active ]] && return 0; call "systemctl $*"; return 1; }; main'
world op=1 docker=1; run
check "failed restart, both back: vpn-cycle once" test "$(count "vpn-cycle --no-build")" = 1
run
check "failed restart, the run after: no vpn-cycle" not called vpn-cycle

# With credentials too, a recovery that ends before its restore leaves it noted
fresh; world docker=0
run eval 'systemctl() { [[ "$1" == is-active ]] && return 0; call "systemctl $*"; return 1; }; main'
check "failed restart with credentials: no vpn-cycle yet" not called vpn-cycle
world docker=1; run
check "failed restart with credentials, Docker back: vpn-cycle once" test "$(count "vpn-cycle --no-build")" = 1
run
check "failed restart with credentials, the run after: no vpn-cycle" not called vpn-cycle
fresh; world docker=0; echo 3 > "$WATCHDOG_STATE_DIR/state"
run eval 'eval "stub_$(declare -f docker)"; docker() { [[ "$1" != compose ]] || return 1; stub_docker "$@"; }; main'
check "failed cleanup compose: the cleanup ran" called "systemctl stop docker"
check "failed cleanup compose: no vpn-cycle yet" not called vpn-cycle
world docker=1; run
check "failed cleanup compose, Docker back: vpn-cycle once" test "$(count "vpn-cycle --no-build")" = 1
run
check "failed cleanup compose, the run after: no vpn-cycle" not called vpn-cycle

# A healthy gluetun is not a running stack
fresh; world gluetun="running healthy" qbittorrent=exited; touch "$WATCHDOG_STATE_DIR/vpn_restore_pending"; run
check "gluetun healthy, qbittorrent stopped: one vpn-cycle" test "$(count "vpn-cycle --no-build")" = 1

# Exit 75 of vpn-cycle: another cycle runs, which is no failure
queue() { cat "$WATCHDOG_STATE_DIR/notification_queue" 2>/dev/null; }
restore() { run eval 'load_credentials; restore_vpn_stack'; }
fresh; world vpnrc=75; restore
check "vpn-cycle exit 75: no message" not queued
check "vpn-cycle exit 75: logged" logged "Another vpn-cycle.sh is running"
fresh; world vpnrc=1; restore
check "vpn-cycle failed: says to run make up" grep -q "make up in homelab-private" <(queue)
check "vpn-cycle failed: promises no retry" not grep -q retry <(queue)
VPN_CYCLE="$TMP/no-vpn-cycle.sh"

# The flag is cleared by the local checks; the outside monitor alone does not keep it
fresh; touch "$flag"; echo 3 > "$WATCHDOG_STATE_DIR/state"; world external=0; run
check "flagged, only the outside down: flag gone" test ! -e "$flag"
check "flagged, only the outside down: state 0" state_is 0
fresh; touch "$flag"; world external=0 docker=0; run
check "flagged, Docker down too: flag stays" test -e "$flag"
fresh; containers; touch "$flag"; world disk=0 external=0; run eval 'use_real; main'
check "flagged, disk back, outside down: flag gone" test ! -e "$flag"

# The end of the hold is reported once
restored() { grep -c 'QUEUED NOTIFICATION: ✅ External Access Restored' "$W/log"; }
fresh; world external=0; run
world external=1; run
check "hold ends: one message" test "$(restored)" = 1
check "hold ends: one log line" logged "the external monitor reports up again"
run
check "after the hold: no message" test "$(restored)" = 0

# State 3 from a lost internet, then Docker down: one daemon restart, then hold
fresh; world op=0 internet=0 external=0
run; run
check "lost internet without credentials: state 3" state_is 3
world internet=1 docker=0
restarts=0
for i in 1 2 3; do
  run
  restarts=$((restarts + $(count "systemctl restart docker")))
  check "then Docker down, run $i: state 3" state_is 3
  check "then Docker down, run $i: no reboot" not called reboot
done
check "then Docker down: exactly one daemon restart" test "$restarts" = 1

# A daemon restart that fails outright is still the single one
fresh; world op=0 docker=0; echo 3 > "$WATCHDOG_STATE_DIR/state"
restarts=0
for i in 1 2; do
  run eval 'systemctl() { [[ "$1" == is-active ]] && return 0; call "systemctl $*"; return 1; }; main'
  restarts=$((restarts + $(count "systemctl restart docker")))
done
check "failing daemon restart: tried once, then hold" test "$restarts" = 1

exit "$fail"
