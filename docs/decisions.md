# Decisions & Rationale

Durable "why" narratives pulled out of AGENTS.md to keep it dense. Read on demand.

## 1Password CLI in cron shells

**Every `op`-wrapped cron line must source a profile first.** A cron command runs under a
non-login `sh` (dash here) that reads neither `.profile` nor `.bashrc`, so on its own it
carries no `OP_SERVICE_ACCOUNT_TOKEN`:

```cron
*/10 * * * * [ -r /root/.profile ] && . /root/.profile; /home/jkrumm/homelab/scripts/homelab_watchdog.sh >> /var/log/homelab_watchdog.log 2>&1
```

The `[ -r ]` guard is load-bearing, not decoration. `.` is a POSIX *special builtin*, so
dash aborts the **entire command line** when the file it names cannot be opened — verified
on the dev host 2026-09-21, `dash -c '. /nonexistent; echo REACHED'` prints nothing and
exits 2, while the `[ -r ]`-guarded form reaches the next command with a missing, present
or unreadable file. Unguarded, one absent profile costs every run of the entry, not just
the credential it was meant to supply.

**The token lives in `~jkrumm/.profile`, outside the `BASH_VERSION` guard** — dash skips
the guard body, and a `.bashrc` copy only serves interactive shells. Root's entry is the
one that is easy to miss: it needs the same export in `/root/.profile`, and **nothing in
this repo writes that file**. `setup.sh` creates it when absent, keeps it `0600`, and
reports `Watchdog credentials: NOT CONFIGURED` in its closing summary when the export is
still missing — but the value is a secret an operator pastes in by hand. That gap is what
makes the failure silent: without the token the watchdog runs local repairs only and
cannot alert about it, because its ntfy token is itself read through `op`; only its missing
heartbeat shows in Uptime Kuma.

The rule covers every op-wrapped cron entry, not just the watchdog's, which is why it
lives here rather than in the watchdog's own doc.

**Verify the credential, don't grep for it.** The only check that proves root's *cron*
shell reaches 1Password reproduces that shell instead of approximating it:

```bash
sudo env -i HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin sh -c '. /root/.profile && op whoami'
```

`setup.sh` runs the same command (as `ROOT_OP_CHECK`) from its closing summary, so the
`Watchdog credentials:` line is an authentication, not a match on the export line — a
token that is present, expired or revoked passes a grep and still leaves the watchdog
without credentials. Each part of the shape is load-bearing. `env -i` drops the invoking
environment, without which an `OP_SERVICE_ACCOUNT_TOKEN` already exported in the
operator's shell makes `op whoami` succeed against *their* token; `PATH` is then passed
explicitly, because `env -i` clears it and the apt package's `op` lives at `/usr/bin/op`
— omit it and the check fails closed on a correctly configured host. Sourcing the
profile under `sh` rather than bash is the last piece: it is what cron does, so a token
parked behind the `BASH_VERSION` guard that a stock `.profile` puts there fails here too,
instead of passing and hiding the outage. `sudo -i` alone is not this check — it only
opens a shell, so a following `op whoami` runs in the shell that typed it, authenticating
the wrong token and reporting the failure as success.

## Build-cache pruning (locally-built services)

**proton-bridge is the locally-built service** (Watchtower can't auto-update it). After code changes use `make proton-bridge-deploy`, which uses `--no-cache`. (image-share and garmin-collector were the others until they were decommissioned, see the end of this file.)

**`--no-cache` on every build is why the disk fills, so every build target self-prunes.**
Each rebuild leaves a whole build-cache layer set plus a dangling image; unbounded that
reached **108 GB of build cache (2552 entries) and 350 dangling images** by 2026-08 —
more disk than every photo on the box. `$(PRUNE)` is appended to
`proton-bridge-deploy` and every other build target, so the garbage is collected by whoever
makes it. Two deliberate choices in it:

- **Bounded, not zeroed** (`--max-used-space 10GB`). Build Dockerfiles can use
  `--mount=type=cache` for their package caches, and those mounts live *in* the
  build cache — an uncapped `builder prune -a` deletes them too, so the next build
  recompiles the C extensions from source, which is the exact thing those mounts exist
  to avoid. Docker 29's flag is `--max-used-space`; `--keep-storage` is gone.
- **`image prune -f`, never `-a`.** Dangling-only. A tagged image is never touched,
  because some pinned tags no longer resolve upstream and the local copy is the only one
  left — see the karakeep-chrome migration in `.claude/skills/upgrade-stack/SKILL.md`.

**What no prune target can reach:** images of *decommissioned* services stay tagged
forever (obsidian, calibre, librechat, mongo… ~25 GB as of 2026-08-27). Removing one is
a deliberate `docker rmi <tag>` after confirming it is in neither compose file. Careful
with the check — a locally-built image is referenced by the container as
`homelab-image-share`, not `homelab-image-share:latest`, so a naive exact-match grep
reports it as orphaned when it is live.

## Wiring a new Uptime Kuma push monitor — fully agentic

**Wiring a new push monitor is fully agentic — no browser, no biometric, no human.** Done end to end for `Image Share Reverse-Backup - Push` (id=219) on 2026-08-07. Two facts make it so, and both contradict what this repo used to assume:

- **`make uk-sync` creates push monitors declaratively and the `pushToken` is readable in the same session** — `api.get_monitor(<id>)["pushToken"]`, via the snippet in the global CLAUDE.md. Only `active` is genuinely unsupported for push monitors.
- **HomeLab's 1Password credential is a *service account* with write access to the `homelab` vault** — `op item create` / `op item edit` both work non-interactively over ssh. So the field can be written from an agent; it is *not* biometric-gated like `op://Private/*` on the Macs. (`op` over ssh needs `< /dev/null`, otherwise it tries to parse stdin as JSON and dies with `invalid JSON in piped input`.)

Match the item's existing convention when writing: on `homelab/image-share`, secrets are `CONCEALED`, so a push URL goes in as `KUMA_PUSH_URL[concealed]=…`.

**The one hard ordering constraint: the 1Password field must exist BEFORE the `op://` ref lands on the server.** `OP := op run --env-file=.env.tpl --` wraps *every* target here, `op run` exits 1 on an unresolvable ref, and `uk-sync` git-pulls before it runs — so a ref to a missing field bricks `deploy`, `up`, `restart`, `uk-sync` and both image-share targets at once, with no way left to create the monitor that mints the token. The safe sequence is: ship the `.env.tpl` line **commented out** → `make uk-sync` → read the `pushToken` → write the field → uncomment → `make image-share-restart`. Commenting out is not caution for its own sake: unset, compose expands the var to empty and image-share's `env.ts` defaults it to `''`, so the service stays healthy with the heartbeat dormant.

## Tailscale + Caddy — durable insights from the 2026-02 migration

The phase-by-phase migration plan (`docs/TAILSCALE.md`) shipped and was deleted once every
phase landed; these three decisions are the parts worth keeping:

- **Dual HTTP/HTTPS Caddy.** Caddy serves both `http://` (port 80, for cloudflared) and
  `https://` (port 443, for Tailscale) variants of every site block. The global
  `auto_https disable_redirects` setting keeps HTTPS cert provisioning working but removes
  the HTTP→HTTPS redirect, so cloudflared can connect via `http://caddy:80` without a 301.
  Caddy site blocks default to HTTPS-only, so the `http://` variant must be added
  explicitly per block — it is not implied by disabling the redirect.
- **Grey-cloud A records for private services.** DNS for Tailscale-only services (Dozzle,
  FileBrowser, Karakeep) is a Cloudflare A record in DNS-only
  mode (grey cloud) pointing at the HomeLab Tailscale IP — unreachable from the public
  internet, resolves instantly for any Tailscale device.
- **DNS-01 for TLS.** Caddy obtains Let's Encrypt certs via the Cloudflare DNS-01 challenge
  (`caddy-dns/cloudflare` plugin baked into the `caddybuilds/caddy-cloudflare` image), which
  works even for hostnames that only resolve to a private Tailscale IP — no port-80 HTTP-01
  challenge needed.

## image-share decommissioned (2026-10-12)

The `image-share` service (share.jkrumm.com) was decommissioned; sharing moved to shutterflow. Its compose service, Caddy site block, `IMAGE_SHARE_*` secret refs, `make image-share-*` targets and the "Image Share" Uptime Kuma group are gone from this repo. The entries above that mention image-share (build-cache pruning, the push-monitor walkthrough) are kept as history of how those mechanisms were established; the `make image-share-*` targets they name no longer exist.

Data was left on disk on purpose and stays covered by restic: `~/ssd/SSD/Bilder/ImageShare`, `~/ssd/image-share`, `~/ssd/SSD/Dev/image-share` and `~/ssd/SSD/Bilder/B2-Mirror`. The daily B2 `img/` → B2-Mirror reverse-backup cron lived inside the service and died with it, so B2-Mirror no longer refreshes.

## dufs / public.jkrumm.com retired (2026-10-19)

Every file door is Tailscale-only now. dufs served `~/ssd/SSD/Public` publicly (anonymous
read, password write); its one real use, hosting README diagrams, is covered by the `/img`
CDN for public images and by presigned links (B2 `private/`, or `s3.jkrumm.com`) for
one-off shares. The compose service, Caddy block, `DUFS_PASSWORD` ref, Kuma monitors, the
tunnel ingress entry and the DNS record are gone. `~/ssd/SSD/Public` stays on disk and in
restic. Immich's host port 2283 went in the same change — Caddy and Glance reach it over
Docker networks, so the published port was only a LAN door.

## garmin-collector decommissioned (2026-10-25)

Argo now calls Garmin's official Connect Personal API directly with a personal API key, so the `garmin-collector` container is gone, and with it the password login, the MFA-by-email relogin (script, cron entry, push monitor) and the Tailscale route (`garmin.jkrumm.com`). The "Garmin Collector - Push" monitor stays under its old name: it is the heartbeat argo's garmin-sync cron pushes to, and renaming it would mint a new push URL.

## Alerts moved from Slack to ntfy (2026-11-06, Issue 173)

Every alert sender in this repo now publishes to the self-hosted, tailnet-only ntfy
server, never to both: Uptime Kuma (provider `ntfy - Alerts`, code-managed via
`settings.ntfy`) and the watchdog post to topic `alerts`, Watchtower to `updates`, Beszel
alerts are a shoutrrr URL set in the Beszel UI (secret not in git).

What stops: all Slack messages from Kuma, the watchdog, Watchtower and Beszel. The Slack
`#alerts` channel had one human member (the owner) plus bots (Better Stack, Hermes), which
live outside this repo and are untouched. The old Slack items in 1Password were left in
place. Trade-off: ntfy is reachable over the tailnet only, so a Tailscale outage delays
watchdog alerts the way an internet outage already did.

## Every alert has an ntfy topic (2026-11-07, Issue 249)

`docs/ntfy.md` is the one table of ntfy topics (alerts, watchdog, updates, media, briefings,
factory, home, models), `config/ntfy/topics.txt` the list behind it, and `tests/test_ntfy_topics.sh`
keeps the two and the publishers in this repo in step. No Slack sender remains here. The watchdog
stays on `alerts`: it pages, and a second topic for the same reader would only hide its findings.
`watchdog` is for audits that find drift with nothing down. The owner's ntfy account is subscribed
by `make ntfy-subscribe`; ntfy-mac follows the account, the iOS app has no account sync, so its
eight names are added once by hand. The senders in homelab-private, WeatherOrb and agent-workflows
move in their own Issues.

## SSH-session jobs yield to the stack: `user.slice` weight (2026-11-14, Issue 1099)

A 4-worker `cut_windows.py` (weatherorb corpus, `nice -n 19`, alone in the SSH session's
cgroup) held all 4 cores for hours: load 22-29, CPU pressure ~90%, Uptime Kuma's
`/api/push/*` answering in 4-14 s (the UI root stayed at 0.1 s), push monitors Pending,
`SQLITE_CONSTRAINT stat_*` noise. `nice` only orders tasks inside one cgroup, and `ionice`
does not follow dm-crypt's kworkers on `/mnt/hdd`. Containers (system.slice) and SSH jobs
(user.slice) share the root cgroup at equal weight, so the job got ~half the machine however
nice it was.

Fix: `config/systemd/user-slice-batch.conf` (installed by `setup.sh` as
`/etc/systemd/system/user.slice.d/50-batch-weight.conf`) sets `CPUWeight=20` / `IOWeight=20`
on `user.slice`: under contention the stack wins 5:1, an idle host is unaffected. Apply on an
existing host with `sudo install -D -m 644 ~/homelab/config/systemd/user-slice-batch.conf
/etc/systemd/system/user.slice.d/50-batch-weight.conf && sudo systemctl daemon-reload`; verify
`systemctl show user.slice -p CPUWeight` = 20. Rollback: delete the file, `daemon-reload`.

Without root, the only lever is `taskset -cp 0-1 <pid>` on each worker (leaves cores 2-3
free; push 404 latency fell from 4-14 s to 1.7-4.8 s). Kuma itself runs at 30-40% of one core
(single node thread), so it stays slow-ish under any 4-core saturation.

## Image builds yield to the stack: the `lowprio` builder (2026-11-14, Issue 1148)

Load 28-44 for an hour, CPU pressure 93%, `ntfy /v1/health` 2.7 s (15 s timeout from the mini).
The `user.slice` weight above was in place (`CPUWeight=20`); the load that remained was an ad-hoc
`docker compose build --no-cache torrent-app` (a `tsc -b` and a `pip install` at ~50% of a core
each, 10+ kworkers on dm-crypt) on top of two niced batch jobs. A build is not an SSH-session
process: BuildKit runs inside dockerd, so its steps sat in `/system.slice/system.slice:docker:<id>`
at the containers' weight 100 and the `user.slice` weight never reached them.

Fix: `scripts/builder-setup.sh` (`make builder-setup`, also run by `setup.sh`) creates a
`docker-container` builder `lowprio` with `--driver-opt cpu-shares=20` (cgroup weight 6 against
100 for every other container, measured) and `default-load=true` (images land in the daemon
as before), and makes it the user's current builder, so `docker build`, `docker compose build`
and `buildx bake` from any SSH session or agent use it with no flag. Under contention the stack
wins ~16:1, an idle host builds at full speed. Verified: a build through it loaded its image
into the daemon, and a plain `docker compose build` used it. `PRUNE` now caps both builders'
caches (the old `default` one keeps its history until pruned; the new one has its own, so the
first build of a service is cold). The builder is a container: Watchtower may recreate it on a
new `moby/buildkit` tag, which keeps the shares and the cache volume.

Also in this Issue: `immich_machine_learning` inherits the image's healthcheck (`python3
healthcheck.py`, 30 s default), a fresh Python interpreter every 30 s that took ~1 core each
while the host was saturated. `docker-compose.yml` now sets `interval: 120s` / `timeout: 60s`
(Issue 1193: runs took 7-22 s at load 15 on 4 cores, so the first 20 s was one slow fork
from flapping `unhealthy`, which kept Kuma red 07:43-12:11 UTC) and keeps the image's test; confirm with `docker inspect immich_machine_learning --format
'{{json .Config.Healthcheck}}'`. The rest of the in-stack load at that time came from the
homelab-private stack and went there as a signal.

Not fixed on purpose: the load *average* of any saturating batch job stays high (it counts every
runnable task); it already pages no one (`watchdog` topic, Issue 1100). The stack-health signals
are the Kuma monitors and ntfy latency. Rollback: `docker buildx use default && docker buildx rm
lowprio`.

## Beszel alerts: named by system, CPU and load to `watchdog` (2026-11-14, Issue 1100)

*Superseded 2026-11-19: Beszel is removed (see "Beszel removed" below); history only.*

19 of 84 messages on `alerts` in 72 hours were Beszel alerts titled only "Beszel". The hub builds
its own title ("HomeLab CPU above threshold", "Connection to HomeLab is down 🔴") and appends it
as the `title` query parameter of the shoutrrr URL; the stored URL already carried
`?title=Beszel`, which came first and won. The fix is to drop it, not a relay.

The hub keeps one shoutrrr list per hub *user* and has no per-alert routing, so the CPU and load
alerts that a batch job triggers (CPU 80% for 10 min, LoadAvg5 10 for 10 min) live on a second
admin user (`beszel-digest@beszel.invalid`, admin because non-admins may not post to the tailnet
ntfy address) whose URL is `/watchdog?priority=low`. The owner's user keeps temperature, status,
memory and disk on `alerts`. `scripts/beszel-alerts.sh` (`make beszel-alerts`) converges all of
it through a throwaway superuser and the hub's REST API: URLs, system membership, and moving any
CPU/load row the UI added back to the digest user. Idempotent. Rollback: set the owner's
webhook list back in the UI and delete the digest user.

`tailscaled` at 0.3-0.5 core and Uptime Kuma at 0.25-0.4 core during the run, measured:
tailscaled spent 29% of a core on 460 KB/s, all of it one Tailscale SSH stream to the MacBook
(Tailscale SSH terminates in tailscaled's userspace netstack, so every byte is copied and
encrypted there; a saturated run queue makes each wakeup slower). It is the SSH data stream and
nothing else, so bulk data goes over S3/SMB, not `ssh homelab`. Kuma (91 monitors, one node
thread, a 32 MB SQLite) ran 0.24 core at the time of the check and climbs when pushes arrive late: retries and
notifications are extra work, so it amplifies the load it suffers from. No change on either.

Proof of the `user.slice` weight (applied 2026-11-14 07:49 with the documented sudo path;
`systemctl show user.slice -p CPUWeight -p IOWeight` = 20/20). Stress: 4 CPU spinners plus 2
`dd conv=fsync` writers on `/mnt/hdd`, 75 s, as `jkrumm` over SSH, un-niced, on top of a running
4-worker corpus job (load 20-35, CPU pressure ~95%). During it `user.slice` held 1.15 cores and
`system.slice` 2.37. `ntfy /v1/health` through Caddy, measured by a client inside the Caddy
container so the stress cannot starve the client: run 1 19 of 20 under 0.5 s (max 0.64 s), run 2
20 of 20 (max 0.40 s); straight to the ntfy container 20 of 20 (max 0.35 s); Kuma pushes 0.12-0.72 s,
all `{"ok":true}`. Before the weight, with the same stress and the same corpus job, the
same health check took 2-10 s (0 of 20 under 0.5 s; the 10 s ones were timeouts) and one push 7 s.

Measure from inside `system.slice`, not from the mini or the VPS: both were themselves at load
17-120 from weatherorb work and added seconds of TLS-handshake time of their own, and a `curl`
started in the SSH session sits in the starved cgroup (handshakes of 2-7 s). `IOWeight` is
recorded but inert here: both disks run `mq-deadline`, and the weight needs BFQ or iocost; disk
contention is still bounded only by the job count (`docs/ssh-and-batch.md` → Batch jobs).

## The restic backup yields to the stack: `cpu_shares: 20` (2026-11-15, Issue 1330)

Beszel "load above 3 per thread" (15.5 on 4 threads, 15 min). Two jobs held the box: a niced
corpus `verify_cold.py` from an SSH session (already inside `user.slice`, weight 20, one process,
within the Batch jobs rules) and the daily 03:30 `restic-backup` run (127-157% CPU for 17+ min
against its usual 11 min, from `restic backup` hashing and chunking 382 GiB). Restic is a
container, so it sits in `system.slice` at the same weight 100 as ntfy, Kuma and cloudflared:
the `user.slice` weight never reached it. `sar -q` shows the same pattern on 2026-11-14 (load 13
at the 02:40 UTC start, 23 at 03:10) and `ntfy /v1/health` took 1.0-2.7 s instead of 0.06 s.

Fix: `cpu_shares: 20` on `restic-backup` (cgroup weight 6 against 39 for a default container,
measured via `cpu.weight`; the same value as the `lowprio` builder). Under contention the stack
wins; an idle host backs up at full speed. Applied live with `docker update --cpu-shares 20`
(no restart, so the running backup survived); ntfy health fell to 0.24-1.3 s while both jobs
still ran. Not fixed on purpose: the load *average* of a saturating batch job stays high and
pages no one (`watchdog` topic). Rollback: remove the line, `make up`.

### Follow-up: a hard quota, `cpus: 1` (2026-11-15, Issue 1396)

Same alert, load 18-41 for 7+ hours (PSI `cpu some` 95%, ntfy health 0.8-1.0 s). The weight
did not hold: shares only order contenders, every restic thread stays runnable and counts in the
load average. That night the box ran the daily backup, two manual `backup` + `restic check
--read-data-subset` proofs (Issue 1183, `docker exec`, `system.slice`) and the new WeatherOrb WIS2
subscriber (~1 core, 60% of it system time, filed as a signal for that repo). `cpus: 1` (cgroup
`cpu.max 100000 100000`) bounds backup, check and restore drill together; restic fell from 40-157% to
~25% CPU and a throttled thread leaves the run queue. Applied live with `docker update --cpus 1`
(the running check survived). A full backup now takes longer; nothing waits on it. Not fixed here:
the subscriber and `tailscaled` (~1 core, `tx` 1.8 MB/s) still hold the box above 12 while they
run. Rollback: remove the `cpus:` line, `make up`.

## CPU temperature: a watchdog alert with hysteresis, not Beszel (2026-11-15, Issue 1383)

*Still current: the watchdog owns CPU temperature. The Beszel parts below are history (Beszel removed 2026-11-19).*

Beszel's Temperature alert compares one running mean (15 min) to one value (90 °C) and notifies on
every change of side. The package sat at 90 °C, so `alerts` heard "below 89.80", "above 90.33",
"below 89.93", "above 90.47" within 15 hours. Beszel has no hysteresis, so the alert moved to
`check_thermal` in `scripts/homelab_watchdog.sh` (root cron, every 10 min): one sample per run of
the coretemp package, the mean of the last three (30 min), one notification at >= 90 °C and one
at < 85 °C, nothing between; `tests/test_watchdog_thermal.sh` pins it. `make beszel-alerts` deletes
any Temperature row the UI re-adds. Rollback: re-add the alert in the Beszel UI and drop the
`check_thermal` call in `main`.

Why the package sits at 90 °C (measured 09:40-09:50 UTC): `intel_pstate` runs the four N100 cores
at **200 MHz** (below the 700 MHz minimum, 6% of the 3.4 GHz maximum) at 94-96 °C, with the kernel
logging "Package temperature is above threshold, cpu clock is throttled" and 4.1 M package
throttle events since boot; `coretemp` crit is 105 °C. `sar -u` over the morning: 0.5% idle, 55%
user, 44% system. The box is saturated all day (load 17 average, PSI `cpu some` 90%), so it
generates heat at the power limit (`intel-rapl` long term 20 W, short term 25 W, for a 6 W part)
and the thermal control clamps the clock instead: every job's CPU time is inflated up to 17x,
which is also why the load average reads 20-27. The consumers are the ones already measured:
the WeatherOrb WIS2 subscriber (~1 core), `tailscaled` (0.7 core, a stream of Tailscale SSH
sessions from leads on the mini), Uptime Kuma (0.2-0.7 core) and the corpus verify job. Not
fixed here: a lower package power limit (so it holds ~1.5 GHz instead of oscillating to 200 MHz),
cleaning the heatsink/fan and a BIOS fan curve (ACPI reports "No valid trip points", no fan is
OS-controlled) are root or hands-on steps; the watchdog alert now tells the owner when it is a
sustained condition.

The 05:03 CET restart (04:00 UTC) was the planned unattended-upgrades reboot, not a fault: a
`libc6` upgrade on 2026-11-14 06:34 UTC left `/var/run/reboot-required`, the unattended-upgrades log
says "Reboot scheduled for Sun 2026-11-15 04:00:00 UTC", and the previous boot's journal ends in a
clean `systemd-reboot` at 04:00:25 (previous reboots: 13 Nov, 16 Oct and 10 Oct, all at 04:00 UTC).
`setup.sh` says 05:30 since `cff58a2` ("de-collide 04:00"), but the host's
`/etc/apt/apt.conf.d/50unattended-upgrades-local` (written 2026-02-07) still says `04:00` because
`setup.sh` was not re-run: the reboot lands on the 04:00 `immich-backup-check` cron.

## Homelab CPU saturation: what was cut, what needs root (2026-11-15, Issue 1411)

Symptom: the mini's heartbeat pushes to the Kuma endpoint timed out (`curl: (28)`, 199 lines in two
days), load 11-25 on 4 cores. The cause is the throttle in the section above, not a runaway
service: at 200 MHz every job costs up to 17x the CPU time, so ~3 cores of ordinary load saturate
the host. Measured 2026-11-15 12:20 UTC: `orb-capture-wis2-subscriber` ~1.2 cores (already capped
to 1.5 CPUs by WeatherOrb's own compose, not this repo's), Uptime Kuma 0.5-0.9 core (106 monitors,
32 MB DB, no leak: the node main thread runs the checks, just slowly), `tailscaled` 0.7 core
(Tailscale SSH sessions from leads), plus `runc init` bursts of up to 150% CPU.

The exec churn was countable: `docker events` over 45 s showed 8 filebrowser healthcheck execs, 6
each for watchtower, shelfmark, karakeep and gluetun, 3 each for the 60 s/30 s checks. filebrowser's
image checks every **5 s**; its interval is now 60 s in the compose file (the test stays the
image's). The 30 s checks of the other images are left alone: they are a twelfth of the churn.

Needs root, not done by the lead (sudo asks a password): `sudo ~/homelab/scripts/host-tuning.sh`
installs `rapl-power-limit.service` (package limits 20 W/25 W to 8 W/10 W, rollback in the unit)
and sets the unattended-upgrades reboot to 05:30. Success criteria after it: the cores hold above
700 MHz, `sar -u` idle above 0 %, the package under 85 C, the devhost-health log with no `curl: (28)`
over a day. If 8 W is too tight (nothing completes), raise the unit's two numbers; a heatsink/fan
check by hand is still the real fix for a cooler that cannot remove 6 W.

## Immich retired (2026-11-15, Issue 1201)

The owner is fully on Shutterflow, which owns the photo library and its B2 sync, so Immich (four
containers, a 2.7 GB model cache, 1.1 GiB of thumbnails, a nightly dump check, 21 monitor lines)
had no job left. It held 3,314 external assets from the read-only `Bilder/Fuji` copy plus one
upload; the metadata that ended with it: 2 albums, 2 shared links, 100 unnamed face clusters,
5 memories, 9 tags, no favourites.

Kept: one final `pg_dump` plus README under `/mnt/hdd/backups/immich-final/` (restic source
`hermes-backup`; no longer checked by the restore drill since 2026-12-25) and the one uploaded original in
`Bilder/Anderes/Immich-Upload/`. Gone: the containers, images, `model-cache` volume, `immich`
network, Caddy route (DNS is the `*.jkrumm.com` wildcard), Glance widget, `make immich-upgrade`, the
Kuma group and its Better Stack twin, the dump-check cron and push-URL file, the `**/immich/**`
restic excludes, `Bilder/immich` and the three older dumps. VersityGW stays: it serves Shutterflow's
RAW backup, WeatherOrb's archive and the agents, none of it Immich.

The stale `Bilder/Fuji` (3,535 files) and `Bilder/Staging` (951) copies are deleted only where
Shutterflow's B2 masters prefix provably holds the same bytes (B2's own sha1 plus size, matched by
content; the listing carried no recorded sha256). Done 2026-11-16: 2,722 files deleted (all `Fuji`),
1,764 kept with their reasons in `docs/backups.md`; the masters key never entered the mini's cache
(the listing was produced from the MacBook and removed after the match). The `.env.tpl` refs
`homelab/immich/API_KEY` and `homelab/postgres/PASSWORD` are unused now; their 1Password items can go.
Rollback of the service is the final dump plus the pinned image digest in its README.

## The box's CPU budget is written, not enforced per container (2026-11-15, Issue 1464)

Trigger: load 22.8, CPU PSI `some` avg300 81%, Kuma unable to answer a socket.io login in 60 s
(12:37 UTC). `sar -q` shows load 22-29 from 09:00 to 12:30 and 0.22 at 13:00: the saturation was
WeatherOrb V1 (WIS2 subscriber ~1 core, locationforecast, the corpus tar-over-ssh stream through
`tailscaled`), stopped for the V2 rewrite; Issues 1404 and 1405 were cancelled with it. Nothing
homelab-owned was among the top consumers once it stopped.

Measured after the stop (13:00-13:11 UTC): `sar -u` 29% user + 9% system over the first
minutes, then `top` 80% idle; `pidstat -u 60`: smbd 12.5%, Kuma 8.6%, tailscaled 4.8%,
cloudflared 1%, ntfy 0.3% of one core; `docker stats` no container above 11%. Load 0.49 /
1.25 / 6.74, PSI `some` avg10 0.3-0.8%, avg300 falling 2.9 -> 2.3 (the tail of the saturated
window). Per-cgroup `cpu.stat` since boot: Kuma 9500 s of 102000 s total in `system.slice`
(the next is Karakeep 2370 s); `restic-backup` 1385 s with 2807 throttled periods, i.e. the
Issue 1396 quota is doing its job. Window is 11 minutes, not the hour the Issue asks for: the
24 h acceptance (PSI avg300 < 40%, load < 6, no timeout DOWN on a homelab-hosted push monitor)
is counted from the AGENTS.md budget going live.

Decision per the owner's re-scope (PSI under 40%, no starving consumer): ship the budget in
`docs/ssh-and-batch.md` -> *CPU budget* (core reserve 1 core, guests <= 1.5 cores total / 1 each / 3
workers, how a guest declares it) and add no new enforcement. The existing levers already cover
the batch classes: `user.slice` weight 20 (SSH jobs), `lowprio` builder (builds), `restic-backup`
`cpu_shares: 20` + `cpus: 1`. A guest container is limited by its own repo's compose file; there
is no guest slice because nothing deploys here to use one. Not covered by any limit, on purpose:
`tailscaled` carrying bulk SSH data and dm-crypt kworkers (above). Rollback: none; documentation
only.

`make verify` at 13:12 UTC listed `MacMini Drift - Push` DOWN, a Mac mini job, not homelab-hosted
and not CPU-related; left to its owner.

## Beszel removed: ClickStack for everything but CPU temperature (2026-11-19, Issue 2102)

Owner decision 2026-11-17: Beszel is discontinued. Every machine it watched reports host and container metrics to
ClickStack (`docs/host-agent.md`, Issue 2092) with infra alerts routed to the factory door, and the VPS and Mac mini agents
were already gone. Removed here: the `beszel` and `beszel-agent` services and network, the `beszel.jkrumm.com` Caddy route,
`scripts/beszel-alerts.sh` with `make beszel-alerts`, the two Kuma monitors, the Glance iframe and release entry, and the
watchdog's critical-directory check (the Beszel directory was its only entry; the HDD check keeps mount, writability and I/O).

**Checked before removal** (2026-11-19 21:07 UTC, ClickStack, `host.name=homelab`): `system.cpu.utilization`,
`system.memory.utilization`, `system.filesystem.utilization`, `system.cpu.load_average.5m`, `system.network.io`,
`system.cpu.logical.count`, `container.cpu.utilization`, `container.memory.percent` and `container.restarts` had samples in
every one of the last 1440 minutes (no gap, no zero row). The alerts `homelab host silent < 1 sample (10m)`,
`Infra memory >= 90% (15m)`, `Infra filesystem >= 85% (15m)` and `Infra load5 per core >= 8 (30m)` (all grouped by or
filtered to `host.name`, state OK) cover `homelab`.

**Who owns what now.** CPU temperature stays with the watchdog (`check_thermal`, unchanged). Status, memory, disk and
load come from ClickStack. **The CPU 80 % / LoadAvg5 digest on the low-priority `watchdog` topic has no replacement:**
ClickStack has a `CPU utilisation` tile but no CPU alert, and its load alert is a stuck-box page (>= 8 per core for 30 min,
to the factory door), not a digest. A batch job that fills the box now pages no one, which was the point of the digest.

**Data.** `/mnt/hdd/beszel` is moved aside as `/mnt/hdd/beszel.retired-2026`, not deleted; it can be deleted after
2026-12-19 (30 days). Rollback: move the directory back, restore the two compose services, the Caddy block and the Kuma
monitors from git history, `make up`.

## Restore drill and excludes: what a green has to prove (2026-12-25)

The drill sampled whatever files it found, so an emptied source passed, and the one dump it opened
belonged to a retired service. It now requires a file from every mounted source, checks the newest
nightly Postgres dump folder against its `SHA256SUMS` and runs `quick_check` on a fixed list of
application databases, with the host's `sqlite3` on a copy (the restic image has none). The retired
Immich dump stays in the backup, unchecked. The `build`/`dist`/`target`/`.cache` excludes are
anchored to `/sources/Dev` (about 80 MB more in the other sources). The WeatherOrb seal now seals
every well-named file before it exits non-zero on an odd name.
