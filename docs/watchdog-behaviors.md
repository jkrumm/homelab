# Watchdog Failure Scenarios & Recovery Behaviors

This document describes how the HomeLab Watchdog behaves under various failure conditions.

---

## Overview

The watchdog (`scripts/homelab_watchdog.sh`) runs via cron every 10 minutes and provides multi-level self-healing with graduated escalation.

**Key Design Principles:**

- Graduated response (don't reboot for minor issues)
- Self-healing when possible
- Manual intervention as last resort (but auto-recoverable)
- Max 3 reboots per day (prevents reboot loops)

---

## Health Checks Performed

| Check                 | Method                                                      | Depends On       |
| --------------------- | ----------------------------------------------------------- | ---------------- |
| Mount Integrity       | `mountpoint -q /mnt/hdd` + write test                      | Local filesystem |
| Internet Connectivity | Ping 8.8.8.8, 1.1.1.1, 9.9.9.9                              | Network          |
| External Monitor      | BetterStack API (monitor 3001641 = UptimeKuma)              | Internet         |
| Internal Monitor      | UptimeKuma status page (localhost:3010), needs `jq`         | Docker           |
| Docker Health         | systemctl + key containers running                          | Docker daemon    |
| Tailscale Health      | `tailscale status` exit code + retry (independent recovery) | Tailscale        |
| CPU Temperature      | coretemp package, mean of the last 3 runs; ntfy at >= 90 °C, again at < 85 °C | Local sysfs |

**Internal monitor:** down only when Kuma is unreachable or returns an invalid response
(no `config`). Maintenance windows, posted incidents and non-UP monitor beats (from
`/api/status-page/heartbeat/homelab-watchdog`) are logged as information and never fail
the check — the status page holds one group monitor aggregating every child, so an
unrelated DOWN child must not restart Docker. `jq` is required; if it is missing the
watchdog logs an error and exits, it installs nothing.

**Key containers checked:** `caddy`, `cloudflared`, `uptime-kuma`

**Docker that answers nothing:** `docker ps` and `docker inspect` get 30 s (`HEALTH_CHECK_TIMEOUT`), `docker restart` 120 s (`CONTAINER_RESTART_TIMEOUT`). No answer counts as a failed container, so the run reaches the repair. `compose up -d` has no limit.

**Critical HDD directories checked:** none (the HDD check is mount, writability and I/O only; the only directory it used to check, the Beszel data directory, was retired with Beszel, Issue 2102)

**CPU temperature:** `check_thermal` runs first in every watchdog run, on every path (it never fails the run). It appends the coretemp package reading to `thermal_samples` in the state dir, keeps the last three, and queues one "CPU hot" notification when their mean reaches 90 °C and one "cool again" when it falls below 85 °C. Fewer than three samples (fresh state dir, a reboot does not clear them) and an unreadable sensor do nothing. Beszel no longer alerts on temperature (no hysteresis; `docs/decisions.md`).

---

## Network Architecture Context

The watchdog operates in a dual-routing architecture:

```
Public:  Internet → Cloudflare CDN → CF Tunnel → cloudflared → http://caddy:80 → container
Private: Tailscale device → HomeLab TS IP (<tailscale-ip-homelab>) → https://caddy:443 → container
```

**Caddy** is the single routing layer for ALL services. If Caddy dies, both public and private services are unreachable.

**Cloudflared** handles all public traffic. If it dies, only public services are affected (private Tailscale access still works).

---

## Tailscale Health Check

The watchdog monitors Tailscale connectivity to ensure private services remain accessible.

**Check method:**

1. `systemctl is-active tailscaled` — fast daemon pre-check
2. `tailscale status >/dev/null` — functional check (daemon responding, authenticated, connected)
3. Retry once after 5s pause if first attempt fails (handles transient DERP switches). Each call has 15 s (`TAILSCALE_STATUS_TIMEOUT`), so a hung daemon counts as down and cannot hold the lock

**Architecture:** Tailscale is handled **independently** from the main health check pipeline:

- Runs first in `perform_health_checks()`, before the mount check: Tailscale is the only way in, so a missing disk must not skip it. Not in `analyze_failure_and_recover()`
- Does NOT affect the overall health check return value
- Does NOT interact with the Docker/network escalation state (0-4)
- Has its own state file (`/var/lib/homelab_watchdog/tailscale_failing`) to prevent notification spam

**Recovery action:** `systemctl restart tailscaled` (watchdog runs as root)

**Notification behavior:**

- First failure: restart attempted, notify only if restart fails
- Repeated failures: restart attempted each cycle, no re-notification (just logs)
- Recovery after failure: notify once ("Tailscale Restored")

**Note:** `restart_network_interface()` (Level 2 escalation) temporarily drops Tailscale when it bounces the default interface. After the interface comes back, `tailscaled` reconnects automatically.

---

## Failure Scenarios

### 1. Internet Outage (ISP Down)

**What fails:**

- `check_internet_connectivity` - can't ping external DNS
- `check_external_monitor` - can't reach BetterStack API
- UptimeKuma external HTTP monitors show DOWN

**What keeps working:**

- Docker container monitors (via docker-socket-proxy)
- UptimeKuma web UI (localhost access)
- All containers continue running
- Private Tailscale access (if ISP supports Tailscale DERP relay)

**Watchdog behavior:**

| State at the failing run | Action | State after a failure |
|-|-|-|
| 0, 1 | Wait up to 10 min for the internet (checks every 60 s) | 2 |
| 2 | Restart the network interface (won't fix an ISP issue) | 3 |
| 3, 4 | Reboot, max 3 per day, then the `manual_intervention_required` flag | unchanged |

The reboot needs 1Password to answer while the pings fail. It usually does not, so the run holds
at 3 (scenario 9).

**Recovery:**
Once the internet returns, the next run finds the local checks healthy, clears the flag and resumes
normal operation.

**Notifications:**
ntfy notifications are queued during outage, flushed when internet returns.

---

### 2. Docker Service Crash

**What fails:**

- `check_docker_health` - key containers not running
- `check_internal_monitor` - UptimeKuma may be down
- `check_external_monitor` - BetterStack detects services down

**What keeps working:**

- Internet connectivity
- Mount integrity

**Watchdog behavior:**

| State at the failing run | Action | State after a failure |
|-|-|-|
| 0, 1, 2 | Restart the Docker daemon + `docker compose up -d` (2 is where an internet loss leaves the state) | 3 |
| 3 | Deep cleanup: stop and start the daemon, `compose up -d`; no `docker system prune`, no `docker stop` (Docker does not start again what was stopped by hand) | 4 |
| 4 | Reboot | unchanged |

At state 3 or 4 with the external monitor and the internal monitor down as well, the run reboots
at once. A restart, cleanup or reboot waits for a running restic (below).

**Recovery:**
Usually resolves at state 1 (simple Docker restart).

**Note on Caddy:** If only Caddy crashes, Docker health check catches it immediately (caddy is in key_containers). Docker restart brings it back with all routes intact — no config or cert loss since `caddy_data` and `caddy_config` are Docker volumes.

---

### 3. HDD Mount Failure

**What fails:**

- `check_mount_integrity` - /mnt/hdd not accessible
- Containers with HDD volumes fail to (re)start — the bare `/mnt/hdd` mountpoint is
  `chattr +i`, so Docker cannot create stand-in dirs on the SSD
  (`scripts/hdd-mountpoint-guard.sh`). Already-running ones keep their stale view: stop them.
  After the HDD is back: run the guard script (root), then `make up`.

**What keeps working:**

- UptimeKuma (SSD), Caddy, cloudflared, Glance (no HDD dependency)
- Not Karakeep: its data and Meilisearch index sit on the HDD

**Watchdog behavior:**

1. **Attempts and diagnosis:**
   - No `/etc/fstab` entry for `/mnt/hdd` → named as such, manual intervention
   - USB device not connected → manual intervention (hardware issue)
   - Mapper missing, or **stale** (bound to a device node that vanished) → LUKS reopen (below)
   - Reopen return code: cooldown holds the state; a failure retries (0→1→2) and then flags manual
     intervention; a refused fsck or an unlockable non-empty mountpoint flags at once

2. **Recovery attempts:**
   - Mapper healthy: try `mount /mnt/hdd` up to 3 times, verify with a write test. With Docker
     already running, containers that started without the disk still see the empty directory, so
     every container with a mount under `/mnt/hdd` (`docker inspect`, any compose project) gets a
     `docker restart`, which also starts a stopped one. Docker itself keeps running, and there is no
     `compose up`. Containers with restart policy `no` (the VPN stack) come back through
     `restore_vpn_stack`. While restic runs, `restic-backup` is left alone and noted in
     `backup_restart_pending`; the first run after restic ends restarts it
   - Otherwise, or if remounting failed: **LUKS reopen** (`reopen_encrypted_hdd`) — stop
     Docker, unmount, `cryptsetup close`, `cryptdisks_start` (crypttab keyfile, by UUID),
     `e2fsck -p`, mount, write test, start Docker, `restore_vpn_stack`. Docker comes back
     whenever that is safe — HDD mounted, or the bare mountpoint immutable
     (an empty one is locked with `chattr +i` on the spot) — and every run starts a Docker
     it finds down and safe, so a killed reopen can't leave the host dark. The watchdog
     never deletes: if the bare mountpoint holds files, Docker stays stopped and manual
     intervention is flagged (inspect, then `hdd-mountpoint-guard.sh`). A manual
     `systemctl stop docker` is undone within 10 minutes, as before. The escalation
     ladder's own Docker restarts (`restart_docker_services`, `force_docker_cleanup`) pass
     the same check; a refusal flags manual intervention instead of climbing to a reboot.
     One reopen per hour (`HDD_REOPEN_COOLDOWN`, successful ones included) so a flapping enclosure can't bounce Docker every run; a cooldown skip holds the escalation state, and a failed reopen never enters the reboot ladder — after 3 failures it flags manual intervention. A busy mountpoint aborts (no lazy unmount).
   - On success it logs the drive's SMART power counters — rising `Power_Cycle_Count` /
     `Power-Off_Retract_Count` mean the drive lost power; flat ones point at the USB link.

**Why the reopen exists (2026-10-27):** the enclosure dropped off USB for a second and
re-enumerated as `sdc` — the open mapper still held `sdb`, so the kernel could not reuse
the name. dm-crypt stayed bound to the vanished `sdb2`, ext4 aborted its journal and went
read-only, and the old recovery remounted the same dead mapper three times before flagging
manual intervention. Every HDD-backed service was down for ~40 minutes.

**Manual intervention required for:**

- Physical HDD disconnection (but a flagged run keeps retrying recovery, so a drive that
  comes back is reopened without a human)
- LUKS partition absent although the adapter is present
- `e2fsck -p` refusing to repair — sets `hdd_fsck_needs_human`, which blocks every automatic mount/reopen until a human runs `e2fsck -f -y` and removes it
- A reopen that keeps failing (failing drive or link)

**SMART baseline** (ST18000NM003D, 2026-10-27, after the drop): `Power_Cycle_Count` 40,
`Power-Off_Retract_Count` 13, `UDMA_CRC_Error_Count` 0, 0 reallocated/pending sectors.

---

### 4. Cloudflare Tunnel Down (cloudflared crash)

**What fails:**

- External access to public services (glance, uptime)
- `check_external_monitor` - BetterStack sees UptimeKuma as down

**What keeps working:**

- All containers running locally
- Private Tailscale services (dozzle, etc.) — unaffected
- `check_docker_health` catches cloudflared down (it's in key_containers)
- `check_internal_monitor` passes (localhost access)

**Watchdog behavior:**

Docker health check detects cloudflared is down → restarts Docker → cloudflared comes back.

If Docker health, internet and the internal monitor pass but BetterStack is down → "external-only failure":

| Hold file | Action |
|-|-|
| absent | Restart `cloudflared caddy` once, re-check; still down → create `external_monitor_hold` |
| present | No host action (no NIC restart, cleanup or reboot), no new notification, run reports failure |

The escalation state goes back to 0 in both cases, because every local check passes: the next real
failure starts at the first rung. A run whose external check passes removes the file and notifies
"External Access Restored", once.

On hold the log says the external monitor still reports down while the box is healthy
(probably BetterStack, its token or the Cloudflare edge).

---

### 5. Caddy Down

**What fails:**

- ALL services (both public and private) are unreachable
- `check_external_monitor` - BetterStack sees UptimeKuma as down
- `check_docker_health` catches caddy down (it's in key_containers)

**What keeps working:**

- All backend containers still running
- UptimeKuma accessible on localhost:3010 (bypasses Caddy)

**Watchdog behavior:**

Docker health check detects caddy is down → restarts Docker → caddy rebuilds from Caddyfile + cached certs.

**Recovery:** Typically resolves at state 1. Caddy restarts quickly and re-reads Caddyfile. TLS certs are cached in Docker volumes, so no re-issuance needed.

---

### 6. BetterStack API Issues

**What fails:**

- `check_external_monitor` - API unreachable or returns error

**What keeps working:**

- Everything else (this is external service issue)

**Watchdog behavior:**

Built-in retry logic: 3 attempts with exponential backoff (5s, 10s delays).

If BetterStack is genuinely down but homelab is healthy:

- `check_internal_monitor` passes
- `check_docker_health` passes
- Diagnosed as external monitoring issue, not homelab problem: one `cloudflared caddy` restart, then the hold (scenario 4)

---

### 7. Tailscale Down

**What fails:**

- All 7 private services unreachable from Tailscale devices
- SSH via `ssh homelab` (Tailscale IP) fails
- Cross-machine connections (Dozzle hub → VPS agent)

**What the watchdog detects:**

- `check_tailscale_health` fails (`tailscale status` fails after retry)
- Other checks still PASS (internet, BetterStack, UptimeKuma, Docker)

**Watchdog behavior:**

| Cycle               | Action                                                                 |
| ------------------- | ---------------------------------------------------------------------- |
| 1st failure         | Restart `tailscaled`, wait 30s, recheck. Notify only if restart fails. |
| Subsequent failures | Restart `tailscaled` each cycle. Log only (no re-notification).        |
| Recovery            | Notify "Tailscale Restored" once. Clear failure state file.            |

**Key design:** Tailscale is completely independent from the Docker/network escalation state machine. No Docker restarts, no reboots, no escalation for Tailscale-only issues.

**What keeps working:**

- Public services (Cloudflare tunnel path is independent)
- All containers running normally
- Nothing private: SSH, Samba and the S3 gateway are Tailscale-only, so they go dark with
  it. There is no direct-SSH fallback (the old IPv6 `homelab.jkrumm.com` record was removed
  2026-10-20); the last resort is physical access.

---

### 8. Long Outage Recovery (Auto-Healing)

**Scenario:** the manual intervention flag was set during a long outage (3 reboots in a day).

**Old behavior:** Watchdog suspended indefinitely until manual SSH to clear flag.

**Current behavior (improved):**

1. Watchdog still runs every 10 minutes
2. Detects manual intervention flag
3. Runs health checks anyway
4. If every local check passes (mount, internet, internal monitor, Docker) → auto-clears the flag and
   resumes normal operation; the external monitor alone does not keep self-healing suspended
5. If a local check still fails → stays in manual intervention mode

This allows self-healing after extended outages without manual intervention.

---

### 9. 1Password Unreachable (outage, spent budget, bad token)

`op whoami` and `op read` get 20 s each (`OP_TIMEOUT`). When `op` or a required token (BetterStack,
ntfy) is missing, the run goes on without credentials:

| Part | Without credentials |
|-|-|
| Local checks, mount and LUKS repair, Tailscale restart, Docker daemon restart, NIC restart | Run as usual |
| External monitor without its token | Unknown, never counted as down |
| `compose up -d`, `force_docker_cleanup`, reboot | Off |
| `restore_vpn_stack` | Deferred: leaves `vpn_restore_pending` |
| Escalation state | Never above 3; at 3 the run holds without new notifications |
| Notifications | Stay queued |
| Heartbeat | Skipped, so the Kuma push monitor raises the alarm |

A run without credentials that raised the state leaves `escalated_without_credentials`. The first
failing run with credentials then starts the ladder again at 0: the skipped rungs must not count
towards a reboot, and the Docker restart now includes compose.

`restart_docker_services` and `force_docker_cleanup` leave `vpn_restore_pending` before they touch Docker, and `restore_vpn_stack` removes it, so a failed restart, a failed compose call or containers that are not ready in time keep it.

The next run with credentials makes up for a noted VPN restore: once the disk is mounted and Docker is healthy, it removes `vpn_restore_pending` and runs `vpn-cycle.sh --no-build` (900 s), unless gluetun runs healthy and qbittorrent runs. It is one attempt, and a failed cycle leaves homelab-private's sentinel: the message says to run `make up` there. Exit 75 (another cycle holds the lock) is logged, without a message.

A hold at state 3 still allows one daemon restart: when the internet is back and Docker or the internal monitor is down, the run restarts the daemon once, then holds. Such a hold can come from a lost internet alone. Any restart without credentials sets the marker `restarted_without_credentials`, which is removed at state 0.

A missing `base-url` in `config/ntfy/server.yml` only stops the notifications and the heartbeat.

---

## Running restic holds Docker restarts and reboots

A Docker restart, deep cleanup or reboot kills a running backup, check or restore drill. While
`pgrep -x restic` on the host finds a process or does not answer (any exit but 1,
a timeout included), the run holds that step: the escalation state
stays, one notification is queued, and after 6 held runs (about an hour,
`BACKUP_HOLD_MAX_RUNS`) the step goes ahead. The count resets once restic is idle at a later step
or all checks pass. The probe asks the host, not Docker: a hung Docker holds nothing while no restic runs.
Not held: the `cloudflared caddy` restart, the NIC restart and the LUKS reopen.

---

## Escalation States

The state is one number; what a rung does depends on the failure pattern.

| Pattern | State 0, 1 | State 2 | State 3 | State 4 |
|-|-|-|-|-|
| Internet down | wait 10 min → 2 | NIC restart → 3 | reboot | reboot |
| Docker containers down | Docker restart → 3 | Docker restart → 3 | deep cleanup → 4 | reboot |
| Internal monitor down, Docker fine | Docker restart → 3 | deep cleanup → 4 | deep cleanup → 4 | reboot |

A success returns to 0. External-only failures stay at 0 (scenario 4).

---

## Key Configuration Values

| Variable                         | Value         | Purpose                                 |
| -------------------------------- | ------------- | --------------------------------------- |
| `INTERNET_RECOVERY_WAIT`         | 600s (10 min) | Wait for ISP to recover                 |
| `NETWORK_STABILIZE_WAIT`         | 60s           | After network interface restart         |
| `DOCKER_RESTART_WAIT`            | 120s          | After Docker daemon restart             |
| `DOCKER_COMPOSE_STABILIZE_WAIT`  | 60s           | For containers to fully start           |
| `MAX_REBOOTS_PER_DAY`            | 3             | Prevents reboot loops                   |
| `BACKUP_HOLD_MAX_RUNS`           | 6             | Runs a step waits for a running restic  |
| `EXTERNAL_MONITOR_PATIENCE_BUDGET` | 600s (10 min) | Once per recovery, polled every 60 s: wait for BetterStack to detect it |

`verify_recovery` spends that budget only after the local checks pass, and succeeds when the box is
healthy even if BetterStack still reports down: the next run treats that as external-only.

---

## Manual Intervention

**When it's set:**

- 3 reboots in one day
- HDD physically disconnected
- LUKS partition absent / `e2fsck -p` refused
- No `/etc/fstab` entry for the HDD
- The HDD reopen failed repeatedly

**Auto-cleared when:**

- System becomes healthy (all checks pass), or
- HDD recovery succeeds on a flagged run (the flagged branch retries it every run)

**ntfy while flagged:** one "Still Unhealthy" reminder per 6h (`MANUAL_REMINDER_INTERVAL`),
not one per 10-minute run.

**Manual clear (if needed):**

```bash
ssh homelab "sudo rm /var/lib/homelab_watchdog/manual_intervention_required"
```

---

## Log Files

| File                                                     | Purpose                        |
| -------------------------------------------------------- | ------------------------------ |
| `/var/log/homelab_watchdog.log`                          | All watchdog activity          |
| `/var/lib/homelab_watchdog/state`                        | Current escalation level (0-4) |
| `/var/lib/homelab_watchdog/external_monitor_hold`        | External-only failure, restart already done |
| `/var/lib/homelab_watchdog/escalated_without_credentials` | State was raised without credentials |
| `/var/lib/homelab_watchdog/backup_hold_runs`             | Runs a step has waited for restic |
| `/var/lib/homelab_watchdog/backup_restart_pending`       | `restic-backup` still holds pre-remount mounts |
| `/var/lib/homelab_watchdog/reboot_tracker`               | Reboot count for today         |
| `/var/lib/homelab_watchdog/notification_queue`           | Queued notifications           |
| `/var/lib/homelab_watchdog/manual_intervention_required` | Intervention flag              |

---

## Notifications

Notifications are sent to the ntfy `alerts` topic (priority 4 when a queued line carries 🚨, else 3) and grouped together at the end of each watchdog run.

**During outage:** Notifications are queued (can't reach ntfy). The ntfy server is tailnet-only, so a Tailscale outage queues alerts the same way an internet outage does.

**After recovery:** Queue is flushed, all notifications sent in batch.

**Notification types:**

- `🟢 System Restored` - All healthy after issues
- `🌐 Internet Down` - Network connectivity lost
- `🐳 Docker Issue` - Container problems
- `💿 HDD Disconnected` - Storage hardware issue
- `⏸️ Recovery Held` - a restart or reboot waits for restic
- `🚨 CRITICAL` - System reboot initiated
- `⚠️ Manual Intervention` - Automatic recovery suspended

---

## Uptime Kuma Heartbeat

The watchdog sends a heartbeat to an Uptime Kuma push monitor on every completed run that has its credentials.

**Purpose:** Secondary monitoring - if the watchdog itself stops running (cron failure, script crash), Uptime Kuma detects it.

**Behavior:**

- Sent on every run completion (healthy or unhealthy)
- Includes current escalation state in message
- Pushes `status=down` when the manual-intervention flag exists or the state is 3 or higher, `status=up` for states 0-2
- Skipped if the push token (`op://homelab/uptime-kuma/PUSH_TOKEN`) is not readable, or the run has no credentials or ntfy URL

**Configuration:**

- Token read live via `op read 'op://homelab/uptime-kuma/PUSH_TOKEN'` (root's
  `OP_SERVICE_ACCOUNT_TOKEN` session, `load_credentials()`) — not a credentials file
- Push monitor: "HomeLab Watchdog - Push" (interval: 700s, `maxretries: 1`)

---

## Tests

`bash tests/test_watchdog_decisions.sh` sources the watchdog (no side effects, no root) and
asserts the decision table with recording stubs: external-only failure, internal-only
escalation without the NIC rung, Docker down, internet down, the real internal-monitor check
against fixture JSON (maintenance and incidents pass), the restic hold and its end, every HDD repair return code, and the heartbeat status. Its sequence tests
run `main` in a child bash with the script's own `set -e`, several runs in a row against one state
directory: missing credentials, disk gone, Tailscale hanging, the external-only hold and the bounded
`verify_recovery`, the remount with Docker up, the late backup-container restart, the reopen
return codes, the restart guard, the reboot limit and the flagged branch.
