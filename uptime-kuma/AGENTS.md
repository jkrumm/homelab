# Uptime Kuma config-as-code

Monitors are defined in `uptime-kuma/monitors.yaml` and synced via Python script.
**`sync.py` must run ON THE HOMELAB SERVER** — it connects to `localhost:3010`. Never run
locally or on VPS.

```bash
# Preview / apply (public + private merged)
ssh homelab "cd ~/homelab && op run --env-file=.env.tpl -- uptime-kuma/.venv/bin/python uptime-kuma/sync.py --dry-run"
ssh homelab "cd ~/homelab && op run --env-file=.env.tpl -- uptime-kuma/.venv/bin/python uptime-kuma/sync.py --extra-config ../homelab-private/uptime-kuma/monitors.yaml"
```

- **`settings.notifications` is the provider set as code.** sync.py attaches every
  live provider to every leaf and none to any group, so it aborts (exit 3) before
  touching a monitor when the live names differ from the declared list — a
  provider added in the UI would double every alert, one deleted would mute them.
  Providers stay UI-managed, except the ones under `settings.ntfy` (the alert
  provider, token from `NTFY_TOKEN`): sync.py creates and converges that one itself.
- **Alerts go to the factory door only; the watchers keep the ntfy page.** A leaf
  carries every provider except `settings.direct_notifications` (`ntfy - Alerts`);
  only the monitors in `settings.watchers` (the factory's and the mini's own
  heartbeats) carry all, so a dead factory still pages. The factory forwards an
  unsolved alert after 30 minutes. sync.py aborts (exit 4) on a watcher that
  matches no monitor; the table in `docs/ntfy.md` is checked against the list by
  `make test`; `make uk-dry-run` shows live drift as `[NOTIFY-DRIFT]`.
- **A DOWN monitor alerts again** every `resend_hours` (6), because Kuma sends the door webhook
  once and only logs a failure. sync.py converts hours to Kuma's `resendInterval` (DOWN beats:
  rounded-up hours / interval), DB monitors included (live interval); watchers and groups get 0, a
  monitor's own `resend_interval` wins. Pause a monitor meant to stay down.
- **The monitor name is the identity.** sync.py aborts (exit 5, dry-run too) before any
  write when Kuma already holds two monitors with one name, and refreshes the list with
  `getMonitorList` right before every add (the library caches it until that event), refusing (`[ERROR] ... already exists`,
  exit 1) one whose name has appeared. A slow Kuma acks an add late and a retry doubled four monitors on 2026-11-15
  (the duplicate whose push token no host uses stays DOWN). A duplicate already live: keep
  the one whose token is in the host's `~/.config/uptime-kuma/*-push-url`, delete the
  other (`api.delete_monitor`, `--timeout 240` under load), then re-run.
- **`--extra-config` is repeatable** (merged in order; a missing file is skipped).
  `make uk-sync` passes homelab-private's `monitors.yaml` plus
  `uptime-kuma/monitors.mini-door.generated.yaml` — the mini-door fragment is generated
  by dotfiles (`make kuma-door-gen`), never edited here. Its monitors reach the mini at
  `https://${MINI_TAILSCALE_HOST}:8795/h/<name>` (`.env.tpl` → `homelab/config/MINI_TAILSCALE_HOST`,
  the mini's MagicDNS name; the cert is issued for it, so TLS validates normally).
- **Orphan deletion needs every config file loaded.** `make uk-sync` only lists orphans;
  `make uk-delete-orphans` deletes them. sync.py refuses the deletion (exit 1, nothing deleted; the other
  writes still apply) unless each `--require-config` file loaded, since a run without homelab-private's `monitors.yaml` would
  list its monitors as orphans. Run `make uk-dry-run` first and delete only when `[ORPHANS]`
  names just the monitors you mean to drop.
- **`active: false` pauses a monitor**, push monitors included (converged through
  pause/resume; a push monitor without the key keeps its live state).
- **Groups never notify; a group flip in Kuma's event list is dashboard-only.** A planned
  redeploy must not page: in-stack HTTP probes (Dozzle, ntfy, Karakeep, S3 Gateway) carry
  `maxretries: 8` (~8 min at the 60 s retry interval). A heartbeat script under `pipefail`
  never pipes into `head -1` (SIGPIPE kills it silently; `tests/test_pipefail_head.sh`).
- **Push monitors use `maxretries: 1`** with `retry_interval` ≤ 3600 (time-to-DOWN is
  `interval + maxretries × retry_interval`); the exceptions are `Software Factory - Push`, `MacMini Drift - Push`,
  `MacMini Secret Seed - Push`, `Restic Check Weekly - Push`, `Restic Read Check - Push` and
  `Restic Restore Drill - Push` (0) and `Home Line - Watchdog` (2), commented in `monitors.yaml`.
  Creating and wiring a new push monitor: `.claude/rules/uptime-kuma-monitors.md`.
