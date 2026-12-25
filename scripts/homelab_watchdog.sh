#!/bin/bash
set -euo pipefail

# --------------------------------------------------
# HomeLab WatchDog Script - Complete Self-Healing Solution
# --------------------------------------------------
# Multi-level health monitoring with graduated response
# Prevents simultaneous execution with proper locking
# Checks: mount integrity, internet, BetterStack, UptimeKuma, Docker, Tailscale
# --------------------------------------------------

# Configuration
readonly SCRIPT_NAME="homelab_watchdog"
readonly LOCK_FILE="/var/run/${SCRIPT_NAME}.lock"
readonly STATE_DIR="${WATCHDOG_STATE_DIR:-/var/lib/${SCRIPT_NAME}}"  # override: tests only
readonly STATE_FILE="${STATE_DIR}/state"
readonly LOG_FILE="${WATCHDOG_LOG_FILE:-/var/log/${SCRIPT_NAME}.log}"  # override: tests only
readonly QUEUE_FILE="${STATE_DIR}/notification_queue"
readonly ENV_TPL="/home/jkrumm/homelab/.env.tpl"

# Network and service configuration
readonly HOMELAB_DIR="/home/jkrumm/homelab"
readonly HOMELAB_PRIVATE_VPN_CYCLE="${WATCHDOG_VPN_CYCLE:-/home/jkrumm/homelab-private/scripts/vpn-cycle.sh}"  # override: tests only
readonly HDD_MOUNT_POINT="/mnt/hdd"
readonly TAILSCALE_RESTART_WAIT=30
readonly TAILSCALE_FAILURE_FILE="${STATE_DIR}/tailscale_failing"

# Timeouts and intervals (in seconds)
readonly HEALTH_CHECK_TIMEOUT=30
readonly DOCKER_RESTART_WAIT=120
readonly DOCKER_COMPOSE_STABILIZE_WAIT=60  # Time for containers to fully start
readonly INTERNET_CHECK_TIMEOUT=20
readonly INTERNET_RECOVERY_WAIT=600  # Wait 10 minutes for internet to recover naturally
readonly NETWORK_STABILIZE_WAIT=60  # Extended time for network to stabilize
# After a repair: how long to wait for BetterStack to notice. Below the 700 s interval of the
# Kuma push monitor; the run holds the lock while it waits.
readonly EXTERNAL_MONITOR_PATIENCE_BUDGET=600
readonly EXTERNAL_MONITOR_POLL_INTERVAL=60
# Set after the one cloudflared + caddy restart of an external-only failure; a passing
# external check removes it
readonly EXTERNAL_HOLD_FILE="${STATE_DIR}/external_monitor_hold"
readonly TAILSCALE_STATUS_TIMEOUT=15
readonly CONTAINER_RESTART_TIMEOUT=120
readonly OP_TIMEOUT=20  # op whoami / op read only, never `op run`: it would cut a compose start
# Set when a run without credentials raised the state: it skipped rungs, so the first run
# with credentials starts the ladder again
readonly OFFLINE_ESCALATION_FILE="${STATE_DIR}/escalated_without_credentials"
# Set when a run without credentials skipped the VPN restore; the next one with them does it
readonly VPN_RESTORE_PENDING_FILE="${STATE_DIR}/vpn_restore_pending"
# Set by a daemon restart without credentials: the hold at state 3 allows only that one
readonly OFFLINE_RESTART_FILE="${STATE_DIR}/restarted_without_credentials"
readonly RECOVERY_VERIFICATION_RETRIES=3
readonly RECOVERY_VERIFICATION_INTERVAL=30
readonly MOUNT_RETRY_ATTEMPTS=3
readonly MOUNT_RETRY_INTERVAL=30
# Reboot protection
readonly MAX_REBOOTS_PER_DAY=3
readonly REBOOT_TRACKING_FILE="${STATE_DIR}/reboot_tracker"
readonly MANUAL_INTERVENTION_FLAG="${STATE_DIR}/manual_intervention_required"
# While flagged, ntfy hears a "still unhealthy" reminder at most this often, not every run
readonly MANUAL_REMINDER_FILE="${STATE_DIR}/manual_reminder_sent"
readonly MANUAL_REMINDER_INTERVAL=21600
# dm-crypt mapper name of the HDD — its LUKS partition is resolved from /etc/crypttab
readonly HDD_MAPPER_NAME="encrypted_partition"
# A reopen stops Docker; a failing one must not bounce the whole host every 10 minutes
readonly HDD_REOPEN_STAMP="${STATE_DIR}/hdd_reopen_attempted"
readonly HDD_REOPEN_COOLDOWN=3600
# Set when e2fsck -p refuses; blocks every automatic mount/reopen until a human clears it
readonly HDD_FSCK_MARKER="${STATE_DIR}/hdd_fsck_needs_human"
readonly FSTAB="${WATCHDOG_FSTAB:-/etc/fstab}"  # override: tests only
# A Docker restart, cleanup or reboot waits this many runs for a running restic, then goes on
readonly BACKUP_CONTAINER="restic-backup"
readonly BACKUP_HOLD_FILE="${STATE_DIR}/backup_hold_runs"
readonly BACKUP_HOLD_MAX_RUNS=6
# Set when a remount found restic running: the backup container still holds the empty mounts
readonly BACKUP_RESTART_PENDING_FILE="${STATE_DIR}/backup_restart_pending"
# CPU package temperature, with hysteresis (a plain threshold pages on every 0.5 °C
# move around 90). One sample per run; the mean of the last THERMAL_SAMPLES (30 min at the
# 10-min cron) raises one alert at >= THERMAL_HOT_MC and one recovery at < THERMAL_CLEAR_MC.
# Millidegrees, as the kernel reports them. The N100 throttles near 94 °C, so a mean of 90 is "pinned".
readonly THERMAL_HWMON_ROOT="${WATCHDOG_HWMON_ROOT:-/sys/class/hwmon}"  # override: tests only
readonly THERMAL_SAMPLES_FILE="${STATE_DIR}/thermal_samples"
readonly THERMAL_ALARM_FILE="${STATE_DIR}/thermal_alarm"
readonly THERMAL_SAMPLES=3
readonly THERMAL_HOT_MC=90000
readonly THERMAL_CLEAR_MC=85000

# --------------------------------------------------
# Runtime setup - first thing in main, so sourcing this file has no side effects
# --------------------------------------------------
init_runtime() {
    # Create directories with proper permissions
    mkdir -p "$(dirname "$STATE_FILE")" "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE" "$QUEUE_FILE"

    # Locking mechanism - prevents simultaneous execution
    exec 200>"$LOCK_FILE"
    if ! flock -n 200; then
        log "Script already running, exiting"
        exit 1
    fi

    # Trap to ensure cleanup on exit
    trap 'flock -u 200' EXIT
}

# --------------------------------------------------
# Load and validate credentials
# --------------------------------------------------
# Secure credential storage (readonly, not exported to child processes)
_CRED_BETTERSTACK=""
_CRED_NTFY_TOKEN=""
_NTFY_BASE_URL=""
readonly NTFY_SERVER_CONFIG="/home/jkrumm/homelab/config/ntfy/server.yml"
_CRED_UPTIME_KUMA=""
_CREDENTIALS_OK=false

# Never ends the run: an outage or a spent 1Password budget must not stop the local repairs.
# Without credentials: no reboot, deep cleanup, VPN restore, compose, flush or heartbeat.
load_credentials() {
    # ntfy base URL: the same file the ntfy container is configured from
    _NTFY_BASE_URL="$(sed -n 's/^base-url:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}.*/\1/p' "$NTFY_SERVER_CONFIG" 2>/dev/null | head -n1 || true)"
    if [[ -z "$_NTFY_BASE_URL" ]]; then
        log "ERROR: no base-url in $NTFY_SERVER_CONFIG - notifications stay queued, no heartbeat"
    fi

    if ! command -v op &>/dev/null; then
        log "ERROR: op CLI not found - local checks and repairs only"
        return 0
    fi

    if ! timeout "$OP_TIMEOUT" op whoami &>/dev/null; then
        log "ERROR: 1Password unreachable or OP_SERVICE_ACCOUNT_TOKEN invalid - local checks and repairs only"
        return 0
    fi

    # Read secrets from 1Password (not exported to child processes)
    _CRED_BETTERSTACK="$(timeout "$OP_TIMEOUT" op read 'op://homelab/monitoring/BETTERSTACK_TOKEN' || true)"
    _CRED_NTFY_TOKEN="$(timeout "$OP_TIMEOUT" op read 'op://common/ntfy/TOKEN' || true)"
    _CRED_UPTIME_KUMA="$(timeout "$OP_TIMEOUT" op read 'op://homelab/uptime-kuma/PUSH_TOKEN' 2>/dev/null || true)"

    if [[ -z "$_CRED_BETTERSTACK" || -z "$_CRED_NTFY_TOKEN" ]]; then
        log "ERROR: Failed to read required secrets from 1Password - local checks and repairs only"
        return 0
    fi

    _CREDENTIALS_OK=true
}

have_credentials() {
    [[ "$_CREDENTIALS_OK" == true ]]
}

# A run that cannot send its notifications sends no heartbeat either, so Kuma raises the alarm
can_report() {
    have_credentials && [[ -n "$_NTFY_BASE_URL" ]]
}

# --------------------------------------------------
# Utility functions
# --------------------------------------------------
# stdout only on a terminal: cron redirects it into LOG_FILE, which would double every line
log() {
    if [[ -t 1 ]]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S') $1" | tee -a "$LOG_FILE"
    else
        echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG_FILE"
    fi
}

log_quiet() {
    # Only logs to file, not to stdout (for success cases)
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG_FILE"
}

notify() {
    local title="$1"
    local msg="$2"
    echo "${title}: ${msg}" >> "$QUEUE_FILE"
    log "QUEUED NOTIFICATION: $title - $msg"
}

flush_notifications() {
    if [[ ! -s "$QUEUE_FILE" ]]; then
        return 0
    fi

    if ! can_report; then
        log "No credentials or ntfy URL - keeping notifications in queue"
        return 0
    fi

    # Plain-text body: "Title: message" lines rendered as "- Title: message"
    local body
    body=$(sed 's/^/- /' "$QUEUE_FILE")

    # 🚨 anywhere in the queue means the owner is needed now (high); the rest is default
    local priority=3 tags="house"
    if grep -q '🚨' "$QUEUE_FILE"; then
        priority=4
        tags="rotating_light,house"
    fi

    # The token goes through a process-substitution header file, so it never shows in ps
    if curl -sf --max-time 10 \
           -H @<(printf 'Authorization: Bearer %s\n' "$_CRED_NTFY_TOKEN") \
           -H "Title: HomeLab WatchDog" \
           -H "Priority: $priority" \
           -H "Tags: $tags" \
           -d "$body" \
           "$_NTFY_BASE_URL/alerts" > /dev/null 2>&1; then
        : > "$QUEUE_FILE"  # Clear queue on success
        log_quiet "Notifications sent successfully"
    else
        log "Failed to send notifications, keeping in queue"
    fi
}

send_uptime_kuma_heartbeat() {
    # Optional: Send heartbeat to Uptime Kuma push monitor
    # Skip silently if token not configured (allows incremental deployment)
    if [[ -z "${_CRED_UPTIME_KUMA:-}" ]] || ! can_report; then
        return 0
    fi

    local state
    state=$(get_current_state)
    local status="up" msg="state=$state"
    if [[ -f "$MANUAL_INTERVENTION_FLAG" ]]; then
        status="down"
        msg="state=$state,manual-intervention-required"
    elif [[ "$state" -ge 3 ]]; then
        status="down"
        msg="state=$state,escalation-exhausted"
    fi

    # The token is part of the URL, so the URL goes through a config file and never shows in ps
    if curl -s --max-time 10 \
           -K <(printf 'url = "http://localhost:3010/api/push/%s?status=%s&msg=%s&ping="\n' "$_CRED_UPTIME_KUMA" "$status" "$msg") \
           > /dev/null 2>&1; then
        log_quiet "Uptime Kuma heartbeat sent (status=$status, state=$state)"
    else
        log "Failed to send Uptime Kuma heartbeat"
    fi
}

get_current_state() {
    if [[ -f "$STATE_FILE" && -s "$STATE_FILE" ]]; then
        local state
        state=$(cat "$STATE_FILE")
        # Validate that state is a number
        if [[ "$state" =~ ^[0-4]$ ]]; then
            echo "$state"
        else
            echo "0"
        fi
    else
        echo "0"
    fi
}

set_state() {
    local new="$1"
    if ! have_credentials; then
        if ((new > 3)); then new=3; fi
        if ((new > $(get_current_state))); then touch "$OFFLINE_ESCALATION_FILE"; fi
    fi
    if ((new == 0)); then rm -f "$OFFLINE_ESCALATION_FILE" "$OFFLINE_RESTART_FILE"; fi
    echo "$new" > "$STATE_FILE"
    log "State changed to: $new"
}

# --------------------------------------------------
# Health check functions
# --------------------------------------------------
check_internet_connectivity() {
    local verbose="${1:-true}"

    if [[ "$verbose" == "true" ]]; then
        log_quiet "Checking internet connectivity..."
    fi

    # Try multiple DNS servers
    local dns_servers=("8.8.8.8" "1.1.1.1" "9.9.9.9")

    for dns in "${dns_servers[@]}"; do
        if timeout "$INTERNET_CHECK_TIMEOUT" ping -c 1 "$dns" &>/dev/null; then
            return 0
        fi
    done

    # Try DNS resolution as fallback
    if timeout "$INTERNET_CHECK_TIMEOUT" nslookup google.com &>/dev/null; then
        return 0
    fi

    return 1
}

check_external_monitor() {
    local wait_for_recovery="${1:-false}"
    local verbose="${2:-true}"  # Add verbose parameter

    # Unknown is not down: no repair may start because the token is missing
    if [[ -z "$_CRED_BETTERSTACK" ]]; then
        log_quiet "External monitor unknown (no BetterStack token) - not counted as a failure"
        return 0
    fi

    if [[ "$verbose" == "true" ]]; then
        log_quiet "Checking external monitor (BetterStack)..."
    fi

    # Helper function to check BetterStack status
    check_betterstack_status() {
        local resp
        if ! resp=$(timeout "$HEALTH_CHECK_TIMEOUT" curl -s \
                    -H @<(printf 'Authorization: Bearer %s\n' "$_CRED_BETTERSTACK") \
                    https://uptime.betterstack.com/api/v2/monitors/3001641 2>/dev/null); then
            return 1
        fi

        echo "$resp" | jq -e '.data.attributes.status == "up"' &>/dev/null || return 1
        if [[ -f "$EXTERNAL_HOLD_FILE" ]]; then
            rm -f "$EXTERNAL_HOLD_FILE"
            log "External access is back - the external monitor reports up again"
            notify "✅ External Access Restored" "The external monitor reports up again"
        fi
    }

    # First attempt
    if check_betterstack_status; then
        return 0
    fi

    # First attempt failed - retry with exponential backoff before escalating
    if [[ "$wait_for_recovery" == "false" ]]; then
        # Initial check failed - do 2 more retries with exponential backoff
        local retry_delays=(5 10)  # Short delays: 5s, then 10s
        local retry_attempt=1

        for delay in "${retry_delays[@]}"; do
            if [[ "$verbose" == "true" ]]; then
                log "BetterStack check failed - retry $retry_attempt/${#retry_delays[@]} after ${delay}s..."
            fi
            sleep "$delay"

            if check_betterstack_status; then
                if [[ "$verbose" == "true" ]]; then
                    log "✅ BetterStack: UP (recovered on retry $retry_attempt)"
                fi
                return 0
            fi
            ((retry_attempt++))
        done

        # All retries failed
        if [[ "$verbose" == "true" ]]; then
            log "⚠️ BetterStack still down after ${#retry_delays[@]} retries"
        fi
        return 1
    fi

    # If we're checking after recovery, be more patient
    if [[ "$wait_for_recovery" == "true" ]]; then
        log "BetterStack reports down - waiting for monitor to detect recovery..."
        log "Note: BetterStack may take several minutes to detect changes"

        # Wall clock, so slow API answers count against the budget too
        local deadline=$((SECONDS + EXTERNAL_MONITOR_PATIENCE_BUDGET))
        while ((SECONDS + EXTERNAL_MONITOR_POLL_INTERVAL <= deadline)); do
            sleep "$EXTERNAL_MONITOR_POLL_INTERVAL"
            if check_betterstack_status; then
                log "✅ BetterStack reports: UP"
                return 0
            fi
        done

        log "⚠️ BetterStack still reports down after ${EXTERNAL_MONITOR_PATIENCE_BUDGET}s"
    fi

    return 1
}

check_internal_monitor() {
    local verbose="${1:-true}"  # Add verbose parameter

    if [[ "$verbose" == "true" ]]; then
        log_quiet "Checking internal monitor (UptimeKuma)..."
    fi

    # Helper function to check UptimeKuma status
    check_uptimekuma_status() {
        local resp
        if ! resp=$(timeout "$HEALTH_CHECK_TIMEOUT" curl -s \
                    http://localhost:3010/api/status-page/homelab-watchdog 2>/dev/null); then
            return 1
        fi

        # Unreachable or an invalid response is the only failure
        if ! echo "$resp" | jq -e 'has("config")' &>/dev/null; then
            return 1
        fi

        # Maintenance windows and incidents are informational, never a failure
        local incidents_count maintenance_count
        incidents_count=$(echo "$resp" | jq -r '(.incidents // []) | length')
        maintenance_count=$(echo "$resp" | jq -r '(.maintenanceList // []) | length')
        if [[ "$incidents_count" != "0" ]]; then
            log "UptimeKuma info: $incidents_count posted incident(s)"
        fi
        if [[ "$maintenance_count" != "0" ]]; then
            log "UptimeKuma info: $maintenance_count maintenance window(s)"
        fi

        # Per-monitor state is informational too: the status page holds one group
        # monitor aggregating every child, so a single DOWN child must not restart Docker
        local beats not_up
        if beats=$(timeout "$HEALTH_CHECK_TIMEOUT" curl -s \
                   http://localhost:3010/api/status-page/heartbeat/homelab-watchdog 2>/dev/null); then
            not_up=$(echo "$beats" | jq -r '
                (.heartbeatList // {}) | to_entries[]
                | select((.value | length) > 0 and (.value[-1].status != 1))
                | "monitor \(.key)=\(.value[-1].status)"' 2>/dev/null | paste -sd, - || true)
            if [[ -n "$not_up" ]]; then
                log "UptimeKuma info: latest beat not UP (0 DOWN, 2 PENDING, 3 MAINTENANCE): $not_up"
            fi
        fi
        return 0
    }

    # First attempt
    if check_uptimekuma_status; then
        return 0
    fi

    # First attempt failed - retry with exponential backoff
    local retry_delays=(5 10)  # Short delays: 5s, then 10s
    local retry_attempt=1

    for delay in "${retry_delays[@]}"; do
        if [[ "$verbose" == "true" ]]; then
            log "UptimeKuma check failed - retry $retry_attempt/${#retry_delays[@]} after ${delay}s..."
        fi
        sleep "$delay"

        if check_uptimekuma_status; then
            if [[ "$verbose" == "true" ]]; then
                log "✅ UptimeKuma: UP (recovered on retry $retry_attempt)"
            fi
            return 0
        fi
        ((retry_attempt++))
    done

    # All retries failed
    if [[ "$verbose" == "true" ]]; then
        log "⚠️ UptimeKuma still down after ${#retry_delays[@]} retries"
    fi
    return 1
}

check_docker_health() {
    local verbose="${1:-true}"  # Add verbose parameter

    if [[ "$verbose" == "true" ]]; then
        log_quiet "Checking Docker service health..."
    fi

    if ! systemctl is-active --quiet docker; then
        log "Docker service is not running"
        return 1
    fi

    # Check if key containers are running
    local key_containers=("caddy" "cloudflared" "uptime-kuma")
    local failed_containers=()

    for container in "${key_containers[@]}"; do
        # No answer within the limit counts as a failed container
        if ! timeout "$HEALTH_CHECK_TIMEOUT" docker ps --filter "name=$container" --filter "status=running" \
             --format "{{.Names}}" | grep "^$container$" > /dev/null; then
            failed_containers+=("$container")
        fi
    done

    if [[ ${#failed_containers[@]} -gt 0 ]]; then
        log "Failed containers: ${failed_containers[*]}"
        return 1
    fi

    return 0
}

check_tailscale_health() {
    local verbose="${1:-true}"

    if [[ "$verbose" == "true" ]]; then
        log_quiet "Checking Tailscale health..."
    fi

    # Quick pre-check: is the daemon running?
    if ! systemctl is-active --quiet tailscaled; then
        log "❌ tailscaled daemon is not running"
        return 1
    fi

    # Functional check: can tailscale status succeed?
    # This verifies: daemon responding, node authenticated, connected to control plane
    if timeout "$TAILSCALE_STATUS_TIMEOUT" tailscale status >/dev/null 2>&1; then
        return 0
    fi

    # Retry once after brief pause (transient during DERP switches or key rotation)
    sleep 5
    if timeout "$TAILSCALE_STATUS_TIMEOUT" tailscale status >/dev/null 2>&1; then
        if [[ "$verbose" == "true" ]]; then
            log "✅ Tailscale: UP (recovered on retry)"
        fi
        return 0
    fi

    log "❌ Tailscale not connected (tailscale status failed after retry)"
    return 1
}

check_mount_integrity() {
    local verbose="${1:-true}"

    if [[ "$verbose" == "true" ]]; then
        log_quiet "Checking critical mount points..."
    fi

    # Check if HDD is mounted
    if ! mountpoint -q "$HDD_MOUNT_POINT"; then
        log "❌ Critical: $HDD_MOUNT_POINT is not mounted"
        return 1
    fi

    # Check if mount is accessible and writable
    local test_file
    test_file="$HDD_MOUNT_POINT/.healthcheck_$(date +%s)"
    if ! touch "$test_file" 2>/dev/null; then
        log "❌ Critical: $HDD_MOUNT_POINT is mounted but not writable (possible I/O error)"
        return 1
    fi
    rm -f "$test_file" 2>/dev/null

    # Only log success when verbose logging is requested
    if [[ "$verbose" == "true" ]]; then
        log_quiet "✅ All mount points healthy"
    fi
    return 0
}

# --------------------------------------------------
# Mount recovery function
# --------------------------------------------------
attempt_mount_recovery() {
    log "🔧 Attempting to recover mount: $HDD_MOUNT_POINT"

    # Get device info from /etc/fstab
    local mount_device
    mount_device=$(hdd_fstab_device)

    if [[ -z "$mount_device" ]]; then
        log "⚠️ No /etc/fstab entry for $HDD_MOUNT_POINT"
        return 1
    fi

    log "Found mount device: $mount_device"

    # Check if USB device is connected (VIA Labs SATA adapter)
    if ! lsusb | grep -E "VLI|VIA Labs.*SATA|2109:0715" > /dev/null; then
        log "❌ USB-SATA adapter NOT detected"
        log "The ORICO HDD enclosure is not visible to the system"
        # Already flagged means ntfy already heard it — the flagged branch retries every run
        [[ -f "$MANUAL_INTERVENTION_FLAG" ]] || notify "💿 HDD Physically Disconnected" "USB drive not detected. Check: 1) USB cable connected, 2) ORICO power supply connected, 3) LED on enclosure."
        return 1
    fi
    log "✓ USB-SATA adapter detected"

    if [[ -f "$HDD_FSCK_MARKER" ]]; then
        log "HDD fsck awaits a human — no automatic mount (sudo e2fsck -f -y, then rm $HDD_FSCK_MARKER)"
        return 2
    fi

    # Mapper missing (never unlocked, or the drive came back after a disconnect) or
    # stale (still bound to the vanished device node): only a LUKS reopen helps.
    if [[ ! -e "$mount_device" ]] || hdd_mapping_stale; then
        log "⚠️ $HDD_MAPPER_NAME is missing or bound to a vanished device — reopening"
        reopen_encrypted_hdd
        return $?
    fi
    log "✓ Encrypted partition is unlocked and bound to $(hdd_luks_device)"

    local attempt=1
    while [[ $attempt -le $MOUNT_RETRY_ATTEMPTS ]]; do
        log "Mount recovery attempt $attempt/$MOUNT_RETRY_ATTEMPTS"

        # Try to unmount if somehow partially mounted
        if mountpoint -q "$HDD_MOUNT_POINT"; then
            log "Unmounting $HDD_MOUNT_POINT..."
            umount "$HDD_MOUNT_POINT" 2>/dev/null || true
            sleep 2
        fi

        # Try to mount
        log "Attempting to mount $mount_device to $HDD_MOUNT_POINT..."
        if mount "$HDD_MOUNT_POINT"; then
            log "Mount command succeeded, verifying..."
            sleep 5

            # Verify mount is actually working
            if check_mount_integrity "false"; then
                log "✅ Mount recovery successful!"
                notify "🔧 Mount Recovered" "Successfully remounted $HDD_MOUNT_POINT"
                # A running Docker's containers still see the empty directory they started
                # on; a stopped one (interrupted reopen) starts them on the disk anyway
                if systemctl is-active --quiet docker.service; then
                    hdd_reattach_containers
                else
                    hdd_start_docker_if_safe || true
                fi
                return 0
            else
                log "Mount appears present but failed integrity check"
            fi
        else
            log "Mount command failed"
        fi

        if [[ $attempt -lt $MOUNT_RETRY_ATTEMPTS ]]; then
            log "Waiting ${MOUNT_RETRY_INTERVAL}s before next attempt..."
            sleep "$MOUNT_RETRY_INTERVAL"
        fi

        ((attempt++))
    done

    # A plain remount cannot clear an aborted journal; reopen includes the fsck.
    log "❌ Remount failed after $MOUNT_RETRY_ATTEMPTS attempts — falling back to a full reopen"
    reopen_encrypted_hdd
}

hdd_fstab_device() {
    awk -v m="$HDD_MOUNT_POINT" '$1 !~ /^#/ && $2 == m {print $1; exit}' "$FSTAB"
}

# Restart (or start) every container with a mount on the HDD, whichever compose project it
# is from. Restart policy "no" is the VPN stack, which only vpn-cycle.sh may start. Never
# compose up and never Docker itself: the other containers keep running.
hdd_reattach_containers() {
    local ids listing line name policy sources failed=""
    ids=$(timeout "$HEALTH_CHECK_TIMEOUT" docker ps -aq) || ids=""
    # shellcheck disable=SC2086  # one argument per container id
    listing=$([[ -z "$ids" ]] || timeout "$HEALTH_CHECK_TIMEOUT" docker inspect -f '{{.Name}}|{{.HostConfig.RestartPolicy.Name}}{{range .Mounts}}|{{.Source}}{{end}}' $ids) || true
    if [[ -z "$listing" ]]; then
        log "⚠️ Could not list containers - none restarted after the remount"
        notify "⚠️ Containers Not Restarted" "The HDD is back, but Docker listed no containers: restart the ones with HDD mounts by hand"
    fi

    while IFS= read -r line; do
        IFS='|' read -r name policy sources <<<"$line"
        name="${name#/}"
        [[ "|$sources|" == *"|$HDD_MOUNT_POINT|"* || "|$sources" == *"|$HDD_MOUNT_POINT/"* ]] || continue
        [[ -n "$policy" && "$policy" != "no" ]] || continue
        if [[ "$name" == "$BACKUP_CONTAINER" ]] && restic_running; then
            touch "$BACKUP_RESTART_PENDING_FILE"
            log "restic is running - $name is restarted once it is done"
            continue
        fi
        log "Restarting $name (mounts $HDD_MOUNT_POINT)"
        timeout "$CONTAINER_RESTART_TIMEOUT" docker restart "$name" >> "$LOG_FILE" 2>&1 || failed+=" $name"
    done <<<"$listing"

    if [[ -n "$failed" ]]; then
        log "⚠️ Could not restart:$failed"
        notify "⚠️ Containers Not Restarted" "After the remount these did not restart:$failed"
    fi
    restore_vpn_stack
}

# Any restic process on the host: backup, check or restore drill. The backup container's restic
# runs as a host process, so the host's pgrep sees it without going through Docker, which may be
# the thing that hangs. Only exit 1 means none; a timeout or any other status is an unanswered
# probe and counts as running.
restic_running() {
    local rc=0
    timeout "$HEALTH_CHECK_TIMEOUT" pgrep -x restic >/dev/null 2>&1 || rc=$?
    ((rc != 1))
}

restart_pending_backup_container() {
    [[ -f "$BACKUP_RESTART_PENDING_FILE" ]] || return 0
    check_mount_integrity "false" || return 0
    if restic_running; then
        log "restic still running - $BACKUP_CONTAINER restart stays pending"
        return 0
    fi
    if timeout "$CONTAINER_RESTART_TIMEOUT" docker restart "$BACKUP_CONTAINER" >> "$LOG_FILE" 2>&1; then
        rm -f "$BACKUP_RESTART_PENDING_FILE"
        log "Restarted $BACKUP_CONTAINER, which still held the mounts from before the remount"
    else
        log "⚠️ Could not restart $BACKUP_CONTAINER - trying again next run"
    fi
}

# True when a step that would kill a running restic (Docker restart, cleanup, reboot) has to
# wait. A held step is not a failed one: the caller leaves the escalation state alone.
backup_hold() {
    local step="$1" runs
    if ! restic_running; then
        rm -f "$BACKUP_HOLD_FILE"
        return 1
    fi
    runs=$(cat "$BACKUP_HOLD_FILE" 2>/dev/null || echo 0)
    [[ "$runs" =~ ^[0-9]+$ ]] || runs=0
    if ((runs >= BACKUP_HOLD_MAX_RUNS)); then
        log "restic still running after $runs held runs - going on with the $step"
        return 1
    fi
    echo "$((runs + 1))" > "$BACKUP_HOLD_FILE"
    if ((runs == 0)); then
        notify "⏸️ Recovery Held" "restic is running: the $step waits for it, at most $BACKUP_HOLD_MAX_RUNS runs"
    fi
    log "Holding the $step for restic (run $((runs + 1))/$BACKUP_HOLD_MAX_RUNS)"
    return 0
}

# The LUKS partition behind the HDD mapper, resolved from /etc/crypttab (UUID=…).
hdd_luks_device() {
    local spec
    spec=$(awk -v n="$HDD_MAPPER_NAME" '$1 == n {print $2}' /etc/crypttab)
    [[ "$spec" == UUID=* ]] && spec="/dev/disk/by-uuid/${spec#UUID=}"
    readlink -f "$spec" 2>/dev/null || true
}

hdd_luks_present() {
    [[ -b "$1" ]]
}

# True when the mapper no longer sits on the LUKS partition. A USB re-enumeration
# hands the returning drive a new name (sdb -> sdc, because the open mapper still
# holds sdb) and leaves dm-crypt bound to the vanished node: every I/O fails, ext4
# aborts its journal and goes read-only, and remounting the same mapper changes
# nothing (2026-10-27).
hdd_mapping_stale() {
    local dm slave luks
    [[ -e "/dev/mapper/$HDD_MAPPER_NAME" ]] || return 1
    dm=$(basename "$(readlink -f "/dev/mapper/$HDD_MAPPER_NAME")")
    slave=$(ls "/sys/block/$dm/slaves" 2>/dev/null | head -1) || true
    [[ -n "$slave" && -b "/dev/$slave" ]] || return 0
    luks=$(hdd_luks_device)
    [[ -n "$luks" && "/dev/$slave" != "$luks" ]]
}

# The hazard is HDD containers binding stand-in dirs on the SSD under an unmounted
# mountpoint: safe means mounted, or bare-and-empty-and-immutable. A mounted HDD — even a
# read-only one — just hands them I/O errors, and must not keep the SSD-only services
# (Caddy, Uptime Kuma) down.
hdd_safe_for_docker() {
    mountpoint -q "$HDD_MOUNT_POINT" && return 0
    [[ -z "$(ls -A "$HDD_MOUNT_POINT" 2>/dev/null)" ]] || return 1
    lsattr -d "$HDD_MOUNT_POINT" 2>/dev/null | cut -d' ' -f1 | grep i > /dev/null
}

# Lock an unmounted, EMPTY bare mountpoint (chattr +i). Never deletes anything.
hdd_lock_empty_mountpoint() {
    if ! hdd_safe_for_docker && [[ -z "$(ls -A "$HDD_MOUNT_POINT" 2>/dev/null)" ]]; then
        if chattr +i "$HDD_MOUNT_POINT"; then
            log "🔒 Locked the empty bare $HDD_MOUNT_POINT (chattr +i)"
        fi
    fi
}

# Start Docker unless that would put HDD containers on the SSD. Used at every run start
# and after a reopen, so a killed reopen never leaves Docker down. Locks an unmounted,
# EMPTY mountpoint itself; anything inside it is left for a human (hdd-mountpoint-guard.sh)
# — an unattended run never deletes. Manual `systemctl stop docker` is undone within 10
# minutes, as the Docker health check already did before.
hdd_start_docker_if_safe() {
    hdd_lock_empty_mountpoint
    systemctl is-active --quiet docker.service && return 0
    if ! hdd_safe_for_docker; then
        log "🛑 Docker stays stopped: the bare $HDD_MOUNT_POINT is not empty, or could not be locked"
        return 1
    fi
    systemctl start docker.service
}

# Rebuild the HDD from the LUKS layer up: stop Docker (every HDD container holds the
# dead filesystem), unmount, drop the mapper, reopen it from crypttab (keyfile), fsck,
# mount, then start Docker through hdd_start_docker_if_safe and restore the VPN stack.
# Returns 0 healed, 5 failed (retry after the cooldown), 2 fsck needs a human,
# 3 skipped (cooldown), 4 Docker kept stopped (bare mountpoint unlocked and not empty).
reopen_encrypted_hdd() {
    local luks rc=0
    if [[ -f "$HDD_FSCK_MARKER" ]]; then
        log "HDD fsck awaits a human ($HDD_FSCK_MARKER) — not reopening"
        return 2
    fi
    luks=$(hdd_luks_device)
    if ! hdd_luks_present "$luks"; then
        log "❌ LUKS partition from /etc/crypttab is not present — cannot reopen"
        return 5
    fi

    local last_attempt
    last_attempt=$(cat "$HDD_REOPEN_STAMP" 2>/dev/null || echo 0)
    [[ "$last_attempt" =~ ^[0-9]+$ ]] || last_attempt=0
    if (( $(date +%s) - last_attempt < HDD_REOPEN_COOLDOWN )); then
        log "HDD reopen attempted less than $((HDD_REOPEN_COOLDOWN / 60))m ago — skipping (cooldown)"
        # A previous attempt may have been killed between stop and start
        hdd_start_docker_if_safe || true
        return 3
    fi
    # Stamp before touching Docker: a stop that keeps failing must not bounce it every run
    date +%s > "$HDD_REOPEN_STAMP"

    # Don't bounce Docker for a reopen that cannot work
    if ! cryptsetup isLuks "$luks"; then
        log "❌ $luks has no readable LUKS header — not reopening"
        return 5
    fi

    log "🔧 Reopening $HDD_MAPPER_NAME on $luks — Docker stops for the duration"
    trap 'hdd_start_docker_if_safe || true; exit 1' INT TERM HUP
    if ! systemctl stop docker.socket docker.service; then
        log "❌ Could not stop Docker — leaving the HDD alone"
        rc=1
    fi

    # No lazy unmount: a detached-but-open filesystem plus a forced mapper removal
    # would let fsck run under live writers. Busy means abort and retry.
    if (( rc == 0 )) && mountpoint -q "$HDD_MOUNT_POINT" && ! umount "$HDD_MOUNT_POINT"; then
        log "❌ $HDD_MOUNT_POINT is busy with Docker stopped: $(fuser -m "$HDD_MOUNT_POINT" 2>&1 | tr -s ' ')"
        rc=1
    fi
    if (( rc == 0 )) && [[ -e "/dev/mapper/$HDD_MAPPER_NAME" ]]; then
        # --force only for a mapper whose device vanished; a live but busy one means retry
        if ! cryptsetup close "$HDD_MAPPER_NAME" >> "$LOG_FILE" 2>&1; then
            if hdd_mapping_stale; then
                dmsetup remove --force "$HDD_MAPPER_NAME" >> "$LOG_FILE" 2>&1 || rc=1
            else
                log "❌ $HDD_MAPPER_NAME is busy but not stale — not forcing it"
                rc=1
            fi
        fi
    fi
    if (( rc == 0 )); then
        cryptdisks_start "$HDD_MAPPER_NAME" >> "$LOG_FILE" 2>&1 || rc=1
    fi
    if (( rc == 0 )); then
        local fsck_rc=0
        e2fsck -p "/dev/mapper/$HDD_MAPPER_NAME" >> "$LOG_FILE" 2>&1 || fsck_rc=$?
        log "e2fsck -p exit $fsck_rc"
        # Bit 4 = errors left uncorrected (-p refused): a human decides on -y.
        # 8+ without it is an operational error (busy, transient I/O): just retry.
        if (( fsck_rc & 4 )); then
            touch "$HDD_FSCK_MARKER"
            rc=2
        elif (( fsck_rc >= 8 )); then
            rc=1
        elif ! mount "$HDD_MOUNT_POINT"; then
            rc=1
        elif ! check_mount_integrity "false"; then
            umount "$HDD_MOUNT_POINT" || true
            rc=1
        fi
    fi

    if ! hdd_start_docker_if_safe; then
        if hdd_safe_for_docker; then
            log "❌ Docker failed to start after the HDD reopen"
            if (( rc == 0 )); then rc=1; fi
        elif (( rc != 2 )) && ! mountpoint -q "$HDD_MOUNT_POINT"; then
            # A pending fsck (2) stays the headline; its marker blocks Docker-unsafe retries anyway
            rc=4
        fi
    fi
    trap - INT TERM HUP

    case "$rc" in
        0)
            # The stamp stays: a flapping enclosure must not get a Docker bounce every run
            log "✅ HDD reopened on $luks and mounted read-write"
            # Rising power counters mean the drive itself lost power (enclosure PSU,
            # outage); flat ones point at the USB link (cable, bridge, port).
            log "SMART power counters: $(smartctl -A -d sat "/dev/$(lsblk -no PKNAME "$luks")" 2>/dev/null \
                | awk '$2 ~ /Power_Cycle_Count|Power-Off_Retract_Count|UDMA_CRC_Error_Count/ {printf "%s=%s ", $2, $10}')"
            notify "🔧 HDD Auto-Recovered" "The drive re-attached as $luks; reopened LUKS, fsck clean, remounted, Docker restarted"
            sleep "$DOCKER_COMPOSE_STABILIZE_WAIT"
            restore_vpn_stack
            ;;
        2)
            log "❌ e2fsck -p refused to repair $HDD_MAPPER_NAME — needs a human"
            ;;
        4)
            log "❌ Docker kept stopped — bare $HDD_MOUNT_POINT holds data and could not be locked"
            ;;
        *)
            rc=5
            log "❌ HDD reopen failed — retrying after the cooldown"
            [[ -f "$MANUAL_INTERVENTION_FLAG" ]] || notify "⚠️ HDD Reopen Failed" "Could not reopen the HDD on $luks — retrying in $((HDD_REOPEN_COOLDOWN / 60))m"
            ;;
    esac
    return "$rc"
}

# --------------------------------------------------
# Recovery verification with retries
# --------------------------------------------------
# Success means the box is healthy. The external monitor gets one patience budget once the local
# checks pass; if it stays down, that is an external-only failure for the next run to handle,
# not a reason to climb the ladder.
verify_recovery() {
    log "Verifying recovery..."

    local attempt=1
    while [[ $attempt -le $RECOVERY_VERIFICATION_RETRIES ]]; do
        log "Recovery verification attempt $attempt/$RECOVERY_VERIFICATION_RETRIES"

        # Check all systems (Tailscale excluded - handled independently)
        local internet_ok=false
        local internal_ok=false
        local docker_ok=false

        if check_internet_connectivity "false"; then
            internet_ok=true
        fi

        if check_internal_monitor "false"; then  # verbose=false
            internal_ok=true
        fi

        if check_docker_health "false"; then  # verbose=false
            docker_ok=true
        fi

        if $internet_ok && $internal_ok && $docker_ok; then
            if check_external_monitor "true" "false"; then  # wait_for_recovery=true, verbose=false
                log "✅ Recovery verification successful"
            else
                log "✅ Local recovery verified - external monitor still down, left to the next run"
            fi
            return 0
        fi

        log "Recovery verification failed: Internet=$internet_ok, Internal=$internal_ok, Docker=$docker_ok (external not checked)"

        if [[ $attempt -lt $RECOVERY_VERIFICATION_RETRIES ]]; then
            log "Waiting ${RECOVERY_VERIFICATION_INTERVAL} seconds before next verification attempt..."
            sleep "$RECOVERY_VERIFICATION_INTERVAL"
        fi

        ((attempt++))
    done

    log "❌ Recovery verification failed after $RECOVERY_VERIFICATION_RETRIES attempts"
    return 1
}

# --------------------------------------------------
# Recovery actions with proper timing and verification
# --------------------------------------------------
wait_for_internet_recovery() {
    log "⏳ Internet connectivity lost - waiting for natural recovery..."
    log "Note: Cannot restart router (HomeLab is at remote location)"
    notify "🌐 Internet Down" "Waiting ${INTERNET_RECOVERY_WAIT}s for internet to recover naturally"

    local elapsed=0
    local check_interval=60  # Check every minute

    while [[ $elapsed -lt $INTERNET_RECOVERY_WAIT ]]; do
        sleep "$check_interval"
        ((elapsed += check_interval))

        log "Checking internet connectivity (${elapsed}s / ${INTERNET_RECOVERY_WAIT}s)..."

        if check_internet_connectivity "false"; then
            log "✅ Internet connectivity restored after ${elapsed}s"
            notify "✅ Internet Restored" "Connection recovered after ${elapsed}s"
            verify_recovery
            return $?
        fi
    done

    log "⚠️ Internet still not available after ${INTERNET_RECOVERY_WAIT}s"
    return 1
}

# Restore homelab-private VPN stack after Docker daemon restart.
# Docker restart kills gluetun (which has restart:"no" for security), and the
# vpn-watchdog can't self-heal until its next cycle. Calling vpn-cycle.sh here
# ensures the VPN stack is restored as part of the same recovery operation.
# --no-build and 900 s as in homelab-private's self-healing: a cold build outran 300 s, and
# a cycle that fails leaves a sentinel that stops every retry.
restore_vpn_stack() {
    if ! have_credentials; then
        touch "$VPN_RESTORE_PENDING_FILE"
        log "No credentials - skipping VPN restore, the next run with credentials restores the stack"
        return 0
    fi
    rm -f "$VPN_RESTORE_PENDING_FILE"

    if [[ ! -x "$HOMELAB_PRIVATE_VPN_CYCLE" ]]; then
        log "⚠️ vpn-cycle.sh not found at $HOMELAB_PRIVATE_VPN_CYCLE — skipping VPN restore"
        return 0
    fi

    log "Restoring homelab-private VPN stack..."

    # vpn-cycle.sh sources lib.sh which sets $DC="op run ... docker compose"
    # — no outer op wrapper needed (avoids double-wrapping + latency)
    local exit_code=0
    timeout 900 bash "$HOMELAB_PRIVATE_VPN_CYCLE" --no-build || exit_code=$?
    case "$exit_code" in
        0)
            log "✅ VPN stack restored successfully"
            notify "✅ VPN Restored" "homelab-private VPN stack back online"
            ;;
        75)
            # vpn-cycle.sh could not get its lock: no cycle ran here, another one is at it
            log "Another vpn-cycle.sh is running - it brings the VPN stack up"
            ;;
        *)
            log "⚠️ VPN stack restore failed (exit $exit_code)"
            notify "⚠️ VPN Restore Failed" "vpn-cycle.sh failed (exit $exit_code). The VPN stack may stay down: run make up in homelab-private"
            ;;
    esac
}

# Makes up for a VPN restore that was noted and never ran. Waits for the disk as well: a cycle
# on an unmounted HDD fails and is never retried.
restore_pending_vpn_stack() {
    [[ -f "$VPN_RESTORE_PENDING_FILE" ]] && have_credentials || return 0
    check_mount_integrity "false" && check_docker_health "false" || return 0
    rm -f "$VPN_RESTORE_PENDING_FILE"
    # No answer reads as not running, and the cycle runs
    local gluetun qbittorrent
    gluetun=$(timeout "$HEALTH_CHECK_TIMEOUT" docker inspect -f '{{.State.Status}} {{.State.Health.Status}}' gluetun 2>/dev/null) || gluetun=""
    qbittorrent=$(timeout "$HEALTH_CHECK_TIMEOUT" docker inspect -f '{{.State.Status}}' qbittorrent 2>/dev/null) || qbittorrent=""
    [[ "$gluetun" != "running healthy" || "$qbittorrent" != "running" ]] || return 0
    restore_vpn_stack
}

# The escalation ladder's Docker restarts go through the same SSD guard as the HDD path.
# Refusing flags manual intervention, which also stops the ladder short of a reboot: the
# next run takes the flagged branch.
docker_restart_allowed() {
    hdd_lock_empty_mountpoint
    hdd_safe_for_docker && return 0
    log "🛑 Not restarting Docker: the bare $HDD_MOUNT_POINT is not empty, or could not be locked"
    if [[ ! -f "$MANUAL_INTERVENTION_FLAG" ]]; then
        notify "🚨 Manual Intervention Required" "Docker restart refused: the HDD is unmounted and the bare $HDD_MOUNT_POINT is not empty or could not be locked. Inspect it, then run hdd-mountpoint-guard.sh"
    fi
    set_manual_intervention
    return 1
}

restart_docker_services() {
    log "Restarting Docker services..."
    docker_restart_allowed || return 1
    # Before the call: a restart that fails is still the one the hold at state 3 allows
    have_credentials || touch "$OFFLINE_RESTART_FILE"
    # Noted before the call as well: any way out short of restore_vpn_stack leaves it to a later run
    touch "$VPN_RESTORE_PENDING_FILE"

    if systemctl restart docker; then
        log "Docker service restarted successfully"
        sleep "$DOCKER_RESTART_WAIT"

        if ! have_credentials; then
            restore_vpn_stack  # skipped without credentials, which leaves it pending
            log "No credentials - daemon restart only, compose waits for the next run with credentials"
            check_docker_health "false" || return 1
            verify_recovery
            return $?
        fi

        # Start docker-compose services
        if cd "$HOMELAB_DIR" && op run --env-file="$ENV_TPL" -- docker compose up -d; then
            log "Docker Compose command completed successfully"

            log "Waiting for containers to stabilize..."
            sleep "$DOCKER_COMPOSE_STABILIZE_WAIT"

            # Verify containers are actually ready (not just started)
            log "Verifying container readiness..."
            local ready_count=0
            while [[ $ready_count -lt 3 ]]; do
                if check_docker_health "false"; then
                    log "All containers are running and healthy"
                    restore_vpn_stack  # Docker daemon was restarted — restore homelab-private
                    verify_recovery
                    return $?
                fi
                log "Containers not ready yet, waiting..."
                sleep 20
                ((ready_count++))
            done

            log "Containers failed to become ready"
            return 1
        else
            local compose_exit_code=$?
            log "Failed to start Docker Compose services (exit code: $compose_exit_code)"

            # Even if compose failed, check if services are actually running
            log "Checking if containers are running despite compose failure..."
            if check_docker_health "false"; then
                log "⚠️ Docker Compose reported failure but containers are running - treating as success"
                restore_vpn_stack  # Docker daemon was restarted — restore homelab-private
                verify_recovery
                return $?
            fi

            return 1
        fi
    else
        log "Failed to restart Docker service"
        return 1
    fi
}

restart_network_interface() {
    log "Restarting network interface..."

    # Get the default network interface
    local interface
    interface=$(ip route show default | awk '/default/ {print $5; exit}')

    if [[ -n "$interface" ]]; then
        if ip link set "$interface" down && sleep 5 && ip link set "$interface" up; then
            log "Network interface $interface restarted"
            log "Waiting ${NETWORK_STABILIZE_WAIT} seconds for network to stabilize..."
            sleep "$NETWORK_STABILIZE_WAIT"

            # Verify network connectivity is restored
            if check_internet_connectivity "false"; then
                log "Network connectivity restored"
                verify_recovery
                return $?
            else
                log "Network connectivity not restored after interface restart"
                return 1
            fi
        else
            log "Failed to restart network interface $interface"
            return 1
        fi
    else
        log "Could not determine default network interface"
        return 1
    fi
}

handle_tailscale_failure() {
    log "🔗 Tailscale health check failed - attempting restart"

    if systemctl restart tailscaled; then
        log "tailscaled restarted, waiting ${TAILSCALE_RESTART_WAIT}s for reconnection..."
        sleep "$TAILSCALE_RESTART_WAIT"

        if check_tailscale_health "false"; then
            log "✅ Tailscale recovered after restart"
            if [[ -f "$TAILSCALE_FAILURE_FILE" ]]; then
                rm -f "$TAILSCALE_FAILURE_FILE"
                notify "✅ Tailscale Restored" "tailscaled recovered after restart - private services accessible"
            fi
            return 0
        fi
    fi

    # Restart failed or tailscale still unhealthy
    if [[ ! -f "$TAILSCALE_FAILURE_FILE" ]]; then
        # First failure cycle: notify
        touch "$TAILSCALE_FAILURE_FILE"
        notify "⚠️ Tailscale Down" "7 private services unreachable. tailscaled restart failed."
    else
        # Repeated failure: just log, don't re-notify
        log "⚠️ Tailscale still down (already notified)"
    fi
    return 1
}

handle_tailscale_recovery() {
    if [[ -f "$TAILSCALE_FAILURE_FILE" ]]; then
        rm -f "$TAILSCALE_FAILURE_FILE"
        notify "✅ Tailscale Restored" "Private services accessible again"
        log "✅ Tailscale recovered (was previously failing)"
    fi
}

force_docker_cleanup() {
    if ! have_credentials; then
        log "No credentials - deep Docker cleanup is off"
        return 1
    fi
    docker_restart_allowed || return 1
    log "Performing aggressive Docker cleanup and restart..."

    # No `docker stop` first: Docker does not start again what was stopped by hand, and the
    # compose call below covers this project only. A daemon restart brings everything back.
    # Stop and restart Docker daemon
    touch "$VPN_RESTORE_PENDING_FILE"  # as in restart_docker_services
    systemctl stop docker
    sleep 10
    systemctl start docker
    sleep "$DOCKER_RESTART_WAIT"

    # Restart services
    if cd "$HOMELAB_DIR" && op run --env-file="$ENV_TPL" -- docker compose up -d; then
        log "Docker services restarted after cleanup, waiting for stabilization..."
        sleep "$DOCKER_COMPOSE_STABILIZE_WAIT"

        restore_vpn_stack  # Docker daemon was restarted — restore homelab-private
        verify_recovery
        return $?
    else
        log "Failed to restart Docker services after cleanup"
        return 1
    fi
}

# CPU package temperature in millidegrees (the coretemp hwmon's `Package id 0`), empty if unreadable
read_package_temp() {
    local dir
    for dir in "$THERMAL_HWMON_ROOT"/hwmon*; do
        [[ "$(cat "$dir/name" 2>/dev/null)" == "coretemp" ]] || continue
        cat "$dir/temp1_input" 2>/dev/null || true
        return 0
    done
}

# Hysteresis alert on the mean of the last THERMAL_SAMPLES readings: one notification when it
# reaches THERMAL_HOT_MC, one when it is back under THERMAL_CLEAR_MC, nothing in between.
# Never fails the run: a missing sensor or a short window just does nothing.
check_thermal() {
    local temp
    temp="$(read_package_temp)"
    [[ "$temp" =~ ^[0-9]+$ ]] || return 0

    local samples
    samples="$( { cat "$THERMAL_SAMPLES_FILE" 2>/dev/null || true; echo "$temp"; } | tail -n "$THERMAL_SAMPLES")"
    printf '%s\n' "$samples" > "$THERMAL_SAMPLES_FILE"

    local count
    count="$(wc -l <<<"$samples")"
    ((count >= THERMAL_SAMPLES)) || return 0  # a fresh boot or state dir: wait for a full window

    local sum=0 s
    while read -r s; do sum=$((sum + s)); done <<<"$samples"
    local mean=$((sum / count))

    if [[ ! -f "$THERMAL_ALARM_FILE" ]] && ((mean >= THERMAL_HOT_MC)); then
        touch "$THERMAL_ALARM_FILE"
        notify "🌡️ HomeLab CPU hot" "package averaged $((mean / 1000)) °C over $((count * 10)) min (alert at $((THERMAL_HOT_MC / 1000)), clears below $((THERMAL_CLEAR_MC / 1000)))"
    elif [[ -f "$THERMAL_ALARM_FILE" ]] && ((mean < THERMAL_CLEAR_MC)); then
        rm -f "$THERMAL_ALARM_FILE"
        notify "🌡️ HomeLab CPU cool again" "package averaged $((mean / 1000)) °C over $((count * 10)) min"
    fi
    return 0
}

check_reboot_limits() {
    local today
    today=$(date +%Y-%m-%d)

    # Create tracking file if it doesn't exist
    if [[ ! -f "$REBOOT_TRACKING_FILE" ]]; then
        echo "$today:0" > "$REBOOT_TRACKING_FILE"
        return 0
    fi

    # Read current tracking data
    local tracked_date tracked_count
    IFS=':' read -r tracked_date tracked_count < "$REBOOT_TRACKING_FILE"

    # Reset counter if it's a new day
    if [[ "$tracked_date" != "$today" ]]; then
        echo "$today:0" > "$REBOOT_TRACKING_FILE"
        return 0
    fi

    # Check if we've exceeded the limit
    if [[ "$tracked_count" -ge "$MAX_REBOOTS_PER_DAY" ]]; then
        log "🚨 CRITICAL: Maximum reboots per day ($MAX_REBOOTS_PER_DAY) exceeded"
        log "Creating manual intervention flag - automatic recovery suspended"
        set_manual_intervention
        notify "🚨 MANUAL INTERVENTION REQUIRED" "Max reboots ($MAX_REBOOTS_PER_DAY) reached today. Automatic recovery suspended. Please investigate manually."
        return 1
    fi

    return 0
}

increment_reboot_counter() {
    local today
    today=$(date +%Y-%m-%d)

    local tracked_date tracked_count
    IFS=':' read -r tracked_date tracked_count < "$REBOOT_TRACKING_FILE"

    # Increment counter
    ((tracked_count++))
    echo "$today:$tracked_count" > "$REBOOT_TRACKING_FILE"

    log "Reboot counter: $tracked_count/$MAX_REBOOTS_PER_DAY for $today"
}

set_manual_intervention() {
    touch "$MANUAL_INTERVENTION_FLAG"
    date +%s > "$MANUAL_REMINDER_FILE"
}

clear_manual_intervention() {
    rm -f "$MANUAL_INTERVENTION_FLAG" "$MANUAL_REMINDER_FILE"
}

# The flagged branch runs every 10 minutes; one reminder per MANUAL_REMINDER_INTERVAL.
remind_manual_intervention() {
    local now last
    now=$(date +%s)
    last=$(cat "$MANUAL_REMINDER_FILE" 2>/dev/null || echo 0)
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    if (( now - last < MANUAL_REMINDER_INTERVAL )); then
        return 0
    fi
    echo "$now" > "$MANUAL_REMINDER_FILE"
    notify "⚠️ Still Unhealthy" "Manual intervention still required (reminder every $((MANUAL_REMINDER_INTERVAL / 3600))h)"
}

reboot_system() {
    if ! have_credentials; then
        log "🛑 No credentials - reboot is off"
        return 1
    fi

    # Check if manual intervention is required
    if ! check_reboot_limits; then
        log "🛑 Reboot aborted - manual intervention required"
        return 1
    fi

    log "🚨 INITIATING SYSTEM REBOOT (last resort)"

    # Increment reboot counter
    increment_reboot_counter

    # Log the reason for reboot
    local current_state
    current_state=$(get_current_state)
    log "Reboot triggered at escalation level: $current_state"
    log "System will restart and services should auto-recover"
    log "Reboot count today: $(cat "$REBOOT_TRACKING_FILE" | cut -d: -f2)/$MAX_REBOOTS_PER_DAY"

    # Give notification time to send and flush any pending notifications
    flush_notifications
    sleep 5

    # Ensure all data is written to disk
    sync

    log "System reboot initiated - watchdog will resume after restart"

    # Reboot the system
    reboot
}

# --------------------------------------------------
# Intelligent failure analysis and targeted recovery
# --------------------------------------------------
analyze_failure_and_recover() {
    log "=== System failures detected - initiating recovery ==="

    local current_state
    current_state=$(get_current_state)

    # Ensure current_state is valid
    if [[ ! "$current_state" =~ ^[0-4]$ ]]; then
        current_state=0
        set_state 0
    fi

    if have_credentials && [[ -f "$OFFLINE_ESCALATION_FILE" ]]; then
        log "Credentials are back - the ladder starts again, rungs were skipped without them"
        set_state 0
        current_state=0
    fi

    log "Current escalation state: $current_state"
    log "=== Analyzing failure pattern for targeted recovery ==="

    # Re-verify failures before taking recovery action
    log "Re-checking failed systems to confirm recovery is needed..."
    sleep 2  # Brief pause before re-check

    # Re-run checks to confirm failure (Tailscale excluded - handled independently in
    # perform_health_checks). The diagnosis below uses these results.
    local internet_ok=false
    local external_ok=false
    local internal_ok=false
    local docker_ok=false
    local mount_ok=false

    # The mount is re-checked too: without it a mount-only failure (HDD gone, every
    # other check green) always read as "resolved itself" and sent a healthy heartbeat.
    if check_mount_integrity "false"; then
        mount_ok=true
    fi

    if check_internet_connectivity "false"; then
        internet_ok=true
    fi

    if check_external_monitor "false" "false"; then
        external_ok=true
    fi

    if check_internal_monitor "false"; then
        internal_ok=true
    fi

    if check_docker_health "false"; then
        docker_ok=true
    fi

    # If everything is now healthy, the issue resolved itself
    if $mount_ok && $internet_ok && $external_ok && $internal_ok && $docker_ok; then
        log "✅ Re-check shows all systems healthy - issue resolved itself"
        log "No recovery action needed"
        set_state 0
        return 0
    fi

    log "Re-check confirmed failures: Mount=$mount_ok, Internet=$internet_ok, External=$external_ok, Internal=$internal_ok, Docker=$docker_ok"
    log "Proceeding with recovery actions..."

    # Check mount integrity first - if this fails, try to recover it
    if ! $mount_ok; then
        log "🔍 DIAGNOSIS: Critical mount failure detected"

        # Try to recover the mount first
        local mount_rc=0
        attempt_mount_recovery || mount_rc=$?
        if (( mount_rc == 0 )); then
            log "✅ Mount recovered successfully - resetting state"
            set_state 0
            return 0
        fi
        if (( mount_rc == 3 )); then
            log "HDD reopen in cooldown — holding escalation state $current_state"
            return 1
        fi
        if (( mount_rc == 5 )); then
            # Never the generic ladder: its top rung reboots, which cannot fix a drive
            # the reopen could not. Retry hourly, then hand over to a human.
            if (( current_state < 2 )); then
                set_state $((current_state + 1))
            else
                log "🔍 DIAGNOSIS: HDD reopen keeps failing - requiring manual intervention"
                notify "🚨 Manual Intervention Required" "The HDD reopen failed repeatedly. Check $LOG_FILE, the USB cable and the enclosure power."
                set_manual_intervention
            fi
            return 1
        fi
        if (( mount_rc == 4 )); then
            log "🔍 DIAGNOSIS: bare $HDD_MOUNT_POINT holds data and cannot be locked — Docker kept stopped"
            notify "🚨 Manual Intervention Required" "Docker is stopped: the HDD is unmounted and the bare $HDD_MOUNT_POINT holds data on the SSD. Inspect it, then run hdd-mountpoint-guard.sh"
            set_manual_intervention
            return 1
        fi
        if (( mount_rc == 2 )); then
            log "🔍 DIAGNOSIS: HDD filesystem awaits a human fsck"
            notify "🚨 Manual Intervention Required" "HDD filesystem needs a manual fsck: sudo e2fsck -f -y /dev/mapper/$HDD_MAPPER_NAME, then sudo rm $HDD_FSCK_MARKER"
            set_manual_intervention
            return 1
        fi

        # Only 1 is left, and nothing on this host fixes it: no /etc/fstab entry, or the
        # adapter is gone
        if [[ -z "$(hdd_fstab_device)" ]]; then
            log "🔍 DIAGNOSIS: no /etc/fstab entry for $HDD_MOUNT_POINT"
            notify "🚨 Manual Intervention Required" "/etc/fstab has no entry for $HDD_MOUNT_POINT, so nothing can mount the HDD. Restore the line."
        else
            log "🔍 DIAGNOSIS: HDD physically disconnected - requires manual intervention"
            notify "💿 Manual Intervention" "External HDD is not connected. This requires physical access to reconnect the drive."
        fi
        set_manual_intervention
        return 1
    fi

    local box_ok=false
    if $internet_ok && $internal_ok && $docker_ok; then
        box_ok=true
    fi

    # From state 3 on every rung is a reboot or a deep cleanup, both off without credentials
    if ! have_credentials && ! $box_ok && ((current_state >= 3)); then
        # A lost internet can lead here; a Docker failure after it still gets the plain
        # daemon restart once, which needs no credentials
        if $internet_ok && [[ ! -f "$OFFLINE_RESTART_FILE" ]] && ! { $docker_ok && $internal_ok; }; then
            backup_hold "Docker restart" && return 1
            log "RECOVERY ACTION: Restarting Docker services once without credentials"
            notify "🐳 Docker Issue" "Restarting Docker once, without credentials"
            if restart_docker_services; then
                notify "✅ Services Restored" "Docker restart resolved the issue"
                set_state 0
                return 0
            fi
        fi
        hold_without_credentials
        return 1
    fi

    # If we've been in escalation state 3+ for multiple cycles and still failing, consider reboot
    if [[ "$current_state" -ge 3 ]]; then
        # Check if this is a persistent complex failure pattern
        if ! $external_ok && ! $internal_ok && ! $docker_ok; then
            log "🔍 DIAGNOSIS: Persistent multi-system failure after escalation - system reboot recommended"
            log "RECOVERY ACTION: System reboot (multiple recovery attempts failed)"
            backup_hold "reboot" && return 1
            notify "🚨 PERSISTENT FAILURE" "Multiple systems failing after recovery attempts - system reboot"
            reboot_system
            return 1
        fi
    fi

    # Smart recovery logic based on failure pattern
    if ! $internet_ok; then
        # No internet = network issue, wait for recovery (cannot restart router remotely)
        log "🔍 DIAGNOSIS: Internet connectivity failure - network issue likely"

        case "$current_state" in
            0|1)
                log "RECOVERY ACTION: Waiting for internet to recover naturally"
                notify "🌐 Network Issue" "Internet down - monitoring for recovery"

                if wait_for_internet_recovery; then
                    notify "✅ Network Restored" "Internet connection recovered"
                    set_state 0
                    return 0
                else
                    set_state 2
                    return 1
                fi
                ;;
            2)
                log "RECOVERY ACTION: Restarting network interface"
                notify "🔄 Network Interface" "Internet recovery wait exhausted - restarting network interface"

                if restart_network_interface; then
                    notify "✅ Network Restored" "Network interface restart resolved the issue"
                    set_state 0
                    return 0
                else
                    set_state 3
                    return 1
                fi
                ;;
            *)
                backup_hold "reboot" && return 1
                log "RECOVERY ACTION: System reboot (network recovery exhausted)"
                notify "🚨 Network Critical" "Persistent internet failure - system reboot"
                reboot_system
                ;;
        esac

    elif $internet_ok && ! $docker_ok; then
        # Internet OK but Docker problems = service issue
        log "🔍 DIAGNOSIS: Docker service failure - containers down"

        case "$current_state" in
            0|1|2)  # 2 is where an internet loss leaves the state
                backup_hold "Docker restart" && return 1
                log "RECOVERY ACTION: Restarting Docker services"
                notify "🐳 Docker Issue" "Containers down - restarting Docker services"

                if restart_docker_services; then
                    notify "✅ Services Restored" "Docker restart resolved container issues"
                    set_state 0
                    return 0
                else
                    set_state 3
                    return 1
                fi
                ;;
            3)
                backup_hold "deep cleanup" && return 1
                log "RECOVERY ACTION: Aggressive Docker cleanup"
                notify "🔄 Deep Docker Cleanup" "Standard restart failed - performing deep cleanup"

                if force_docker_cleanup; then
                    notify "✅ Services Restored" "Docker cleanup resolved the issue"
                    set_state 0
                    return 0
                else
                    set_state 4
                    return 1
                fi
                ;;
            *)
                backup_hold "reboot" && return 1
                log "RECOVERY ACTION: System reboot (Docker recovery exhausted)"
                notify "🚨 Docker Critical" "All Docker recovery methods failed - system reboot"
                reboot_system
                ;;
        esac

    elif $internet_ok && $docker_ok && ! $external_ok && $internal_ok; then
        # Everything on the box is healthy and only the external monitor (BetterStack)
        # reports down: transient, or a monitor/token/Cloudflare-edge problem that no
        # action on this host can fix. One cloudflared + caddy restart, then a quiet hold in
        # its own file: the state goes back to 0, so a real failure starts at the first rung.
        log "🔍 DIAGNOSIS: External monitor down, box healthy - external access path or external monitor issue"

        if $box_ok && [[ "$current_state" != "0" ]]; then
            notify "🟢 System Restored" "The box is healthy again - escalation reset (the external monitor still reports down)"
            set_state 0
        fi

        if [[ -f "$EXTERNAL_HOLD_FILE" ]]; then
            log "External monitor still reports down while the box is healthy (probably BetterStack, its token or the Cloudflare edge) - no host action"
            return 1
        fi

        log "RECOVERY ACTION: Restarting external access services (cloudflared + caddy)"
        notify "🔄 External Access" "BetterStack reports down but internal healthy - restarting cloudflared + caddy"

        timeout "$CONTAINER_RESTART_TIMEOUT" docker restart cloudflared caddy 2>/dev/null || true
        sleep 30

        if check_external_monitor "false" "false"; then
            notify "✅ External Access Restored" "cloudflared + caddy restart fixed external access"
            return 0
        fi
        log "External still down after cloudflared+caddy restart - holding, no further host action"
        touch "$EXTERNAL_HOLD_FILE"
        return 1

    else
        # Internal monitor (UptimeKuma localhost) down with Docker OK — genuinely
        # suspicious, services may be in a bad state. Docker restart is justified.
        log "🔍 DIAGNOSIS: Internal monitor down - services may not be accessible"

        case "$current_state" in
            0|1)
                backup_hold "Docker restart" && return 1
                log "RECOVERY ACTION: Light Docker restart (fix service accessibility)"
                notify "🔄 Service Access" "Internal monitor down - restarting Docker services"

                if restart_docker_services; then
                    notify "✅ Access Restored" "Service accessibility restored"
                    set_state 0
                    return 0
                else
                    set_state 3
                    return 1
                fi
                ;;
            *)
                log "RECOVERY ACTION: Escalated recovery"
                escalated_recovery
                return $?
                ;;
        esac

    fi
}

# The reboot and the deep cleanup need credentials: stay at 3 and wait for them, quietly
hold_without_credentials() {
    log "No credentials - reboot and deep cleanup are off, holding at state 3"
    if (($(get_current_state) != 3)); then
        set_state 3
    fi
}

escalated_recovery() {
    local current_state
    current_state=$(get_current_state)

    # The deep cleanup is off without credentials: state 2 gets the plain restart instead
    if ! have_credentials && [[ "$current_state" == "2" ]]; then
        current_state=1
    fi

    case "$current_state" in
        2|3)
            backup_hold "deep cleanup" && return 1
            log "ESCALATION: Force Docker cleanup and restart"
            notify "🔄 Deep Cleanup" "Complex failure - performing deep Docker cleanup"

            if force_docker_cleanup; then
                notify "✅ System Recovered" "Deep cleanup resolved complex issues"
                set_state 0
                return 0
            else
                set_state 4
                return 1
            fi
            ;;
        4)
            backup_hold "reboot" && return 1
            log "ESCALATION: System reboot (last resort)"
            notify "🚨 CRITICAL" "System reboot - all recovery methods exhausted"
            reboot_system
            ;;
        *)
            # Start escalated recovery - Docker restart
            backup_hold "Docker restart" && return 1
            log "ESCALATION: Starting with Docker restart"
            notify "🔄 Complex Recovery" "Complex failure detected - restarting Docker services"

            if restart_docker_services; then
                notify "✅ Services Restored" "Docker restart helped with complex issue"
                set_state 0
                return 0
            else
                set_state 3
                return 1
            fi
            ;;
    esac
}

reset_state_on_success() {
    local current_state
    current_state=$(get_current_state)

    if [[ "$current_state" != "0" ]]; then
        log "Services recovered, resetting escalation state from level $current_state to 0"
        notify "🟢 System Restored" "All services healthy - escalation reset"
        set_state 0
    fi
    rm -f "$BACKUP_HOLD_FILE"
}

# --------------------------------------------------
# Comprehensive health assessment
# --------------------------------------------------
perform_health_checks() {
    # Store results to avoid double-checking
    local internet_ok=false
    local external_ok=false
    local internal_ok=false
    local docker_ok=false
    local mounts_ok=false
    # Every check but the external monitor: what the manual flag is cleared on
    LOCAL_CHECKS_OK=false

    # Tailscale first: it is the only way in, so a missing disk must not skip it.
    # Handled independently, doesn't affect overall result: it has its own recovery
    # (restart tailscaled) and notification state and doesn't trigger Docker/network escalation.
    if check_tailscale_health "true"; then
        handle_tailscale_recovery  # clear failure flag if was previously failing
    else
        handle_tailscale_failure || true  # restart tailscaled, notify once on failure
    fi

    # Mount integrity next - if this fails, the checks below are skipped
    if check_mount_integrity; then  # Default verbose=true for main health checks
        mounts_ok=true
    else
        # If mounts are broken, skip other checks and escalate immediately
        log "🔴 Mount failure detected - skipping other health checks"
        return 1
    fi

    # Check internet connectivity
    if check_internet_connectivity; then
        internet_ok=true
    fi

    # External monitoring (primary)
    if check_external_monitor "false" "true"; then  # wait_for_recovery=false, verbose=true
        external_ok=true
    fi

    # Internal monitoring (secondary/validation)
    if check_internal_monitor "true"; then  # verbose=true
        internal_ok=true
    fi

    # Docker health (infrastructure)
    if check_docker_health "true"; then  # verbose=true
        docker_ok=true
    fi

    if $internet_ok && $internal_ok && $docker_ok; then
        LOCAL_CHECKS_OK=true
    fi

    # Only log failures and summary
    local failed_checks=()
    if ! $mounts_ok; then
        failed_checks+=("Mount Points")
    fi
    if ! $internet_ok; then
        failed_checks+=("Internet")
    fi
    if ! $external_ok; then
        failed_checks+=("External Monitor")
    fi
    if ! $internal_ok; then
        failed_checks+=("Internal Monitor")
    fi
    if ! $docker_ok; then
        failed_checks+=("Docker")
    fi

    # Evaluate results (Tailscale excluded - handled independently above)
    if $external_ok && $internal_ok && $docker_ok && $internet_ok && $mounts_ok; then
        if [[ -n "$_CRED_BETTERSTACK" ]]; then
            log_quiet "🟢 All systems healthy"
        else
            log_quiet "🟢 Box healthy, external monitor unknown"
        fi
        return 0
    else
        log "❌ Failed checks: ${failed_checks[*]}"
        if ! $mounts_ok; then
            log "🔴 CRITICAL: Storage mount failure - system reboot required"
        elif $external_ok && $internal_ok; then
            log "🟡 Monitors healthy but Docker issues detected"
        elif $internal_ok && $docker_ok; then
            log "🟡 Internal systems healthy but external connectivity issues"
        else
            log "🔴 Multiple system failures detected"
        fi
        return 1
    fi
}

# --------------------------------------------------
# Main execution function
# --------------------------------------------------
main() {
    init_runtime
    log_quiet "=== HomeLab WatchDog Started (PID: $$) ==="

    # Without credentials the run goes on with local checks and repairs
    load_credentials

    if ! command -v jq &>/dev/null; then
        log "ERROR: jq not found - install it (apt-get install jq); the watchdog installs nothing itself"
        exit 1
    fi

    # Before any early return below, so every path flushes what it queues
    check_thermal

    # A reopen killed between stopping and starting Docker (SIGKILL, OOM) leaves it down,
    # and no later step restarts it while the HDD is absent. The flock rules out a reopen
    # in flight, so: Docker down + safe for it → start it before anything else.
    hdd_start_docker_if_safe || log "⚠️ Docker is down and was not started at run start"
    restart_pending_backup_container
    restore_pending_vpn_stack

    # Check if manual intervention flag is set
    # Even if set, we still run health checks - if the box is healthy, auto-clear the flag;
    # the external monitor alone does not keep self-healing suspended
    # This allows self-healing after long outages (e.g., ISP down for hours)
    if [[ -f "$MANUAL_INTERVENTION_FLAG" ]]; then
        log "⚠️ Manual intervention flag detected - checking if system has recovered..."

        perform_health_checks || true
        if $LOCAL_CHECKS_OK; then
            log "✅ System healthy - auto-clearing manual intervention flag"
            clear_manual_intervention
            set_state 0
            notify "🟢 Auto-Recovery" "System healthy after manual intervention period - resuming normal operation"
            flush_notifications
            send_uptime_kuma_heartbeat
            log_quiet "=== HomeLab WatchDog completed successfully (auto-recovered) ==="
            return 0
        else
            # A drive that came back (replugged, enclosure power restored) must not
            # wait for a human: keep trying the HDD recovery while flagged.
            # The flag may have another cause (reboot limit): clear it only when the local checks pass.
            if ! check_mount_integrity "false" && attempt_mount_recovery && { perform_health_checks || true; $LOCAL_CHECKS_OK; }; then
                log "✅ HDD recovered while flagged and system healthy - clearing manual intervention flag"
                clear_manual_intervention
                set_state 0
                flush_notifications
                send_uptime_kuma_heartbeat
                return 0
            fi
            log "❌ System still unhealthy - manual intervention still required"
            log "Remove $MANUAL_INTERVENTION_FLAG manually once issue is resolved"
            remind_manual_intervention
            flush_notifications
            send_uptime_kuma_heartbeat
            return 1
        fi
    fi

    # Normal operation - perform health checks
    if perform_health_checks; then
        reset_state_on_success
    else
        if analyze_failure_and_recover; then
            log "=== Recovery successful ==="
        else
            log "=== Recovery failed - escalation continues ==="
        fi
    fi

    # Send any queued notifications (grouped together)
    flush_notifications

    # Send heartbeat to Uptime Kuma (if configured)
    send_uptime_kuma_heartbeat

    log_quiet "=== HomeLab WatchDog completed successfully ==="
    log_quiet "=== HomeLab WatchDog session ended ==="
}

# --------------------------------------------------
# Script execution
# --------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
