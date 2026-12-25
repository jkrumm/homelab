---
paths:
  - uptime-kuma/monitors.yaml
  - ../homelab-private/uptime-kuma/monitors.yaml
---

# Uptime Kuma Monitor Naming Convention

Every leaf monitor name MUST end with a ` - <Type>` suffix, except the one named exception under Pattern. The last ` - ` (space-dash-space) separates the human-readable subject from the monitor's type.

## Pattern

```
<Subject> - <Type>
```

- **Subject** — what is being monitored. May contain ` - ` for namespacing (e.g., `FPP - DB`).
- **Type** — the *last* token, identifies how the check is performed. Always one of the values below.
- **Exception** — `Home Line - Watchdog` (`type: push`) keeps its name: its watchers and `docs/ntfy.md` reference it, and a rename is a live identity change. No other leaf may skip the suffix.

## Allowed type suffixes

| Suffix     | Underlying `type:`           | Use for                                                                |
|------------|------------------------------|------------------------------------------------------------------------|
| `Docker`   | `docker`                     | Docker container health probes                                         |
| `HTTP`     | `http` *or* `keyword`        | Any HTTP/HTTPS endpoint check (incl. keyword-validation responses)     |
| `Push`     | `push`                       | Heartbeat / push monitors fed by external scripts                      |
| `Uptime`   | `keyword` (BetterStack URL)  | External uptime probes against `uptime.betterstack.com/api/...`        |
| `MySQL`    | `mysql`                      | MySQL/MariaDB connection check                                         |
| `Postgres` | `postgres`                   | PostgreSQL connection check                                            |
| `Redis`    | `redis`                      | Redis connection check                                                 |
| `MongoDB`  | `mongodb`                    | MongoDB connection check                                               |

If you add a new monitor type that isn't in the table, add a row here in the same PR.

## Groups

Top-level groups (`groups[].name`) and subgroups (`type: group`) **never** carry a type suffix. They name a category, not a check:

- `HomeLab`, `Local`, `VPS`, `FreePlanningPoker`, `Hermes Agent`, `Websites` — top-level
- `Networking`, `Monitoring`, `Infra`, `Services`, `Files`, `Media`, `Infrastructure` — subgroups

`Local` holds push heartbeats kept alive by a manual/local operation (not HomeLab
server health), so a miss there doesn't make HomeLab look offline.

## Subject conventions

- Use the canonical service name as the subject (`Glance`, `Caddy`, `Watchtower`).
- A service with multiple checks gets the same subject across them: `Glance - Docker` + `Glance - HTTP`, `API - Docker` + `API - HTTP`.
- Backup heartbeats put `Backup` in the subject, type suffix stays `Push`: `Postgres - Backup - Push`, `Restic Backup - Push`, `1Password Backup - Push`. **Never** use `- Backup` as the type suffix — `Backup` describes what's tracked, `Push` describes how.
- **Don't repeat the parent group name in the subject.** The parent group already provides that scope in the UI, so a prefix like `VPS Postgres ...` inside the `VPS` group is decorative noise. Inside `VPS > Infra` use `Postgres - Backup - Push` and `Postgres - DB - Push`, not `VPS Postgres Backup - Push`. Same for `HomeLab > Media` etc.
- Exception — keep a namespace prefix when the parent is a *flat* group containing multiple distinct services that share an external identity. `FreePlanningPoker` children all use `FPP - <service> - <type>` (e.g. `FPP - Frontend - HTTP`, `FPP - DB - MySQL`) because they're a tightly-related family rendered flat, not split into subgroups. The last ` - ` still wins as the type separator.

## Examples

✅ Correct:
```
Glance - Docker
Glance - HTTP
Restic Backup - Docker
Restic Backup - Push
FPP - Frontend - HTTP                # FPP family kept flat, namespace prefix OK
FPP - DB - MySQL
FPP - Analytics Readmodel - Push
Postgres - Backup - Push             # inside VPS > Infra, no VPS prefix
Postgres - DB - Push
Photos - HTTP
Photos - Uptime
EmailGateway - HTTP
```

❌ Wrong:
```
Photos                          # missing type suffix
EmailGateway                    # missing type suffix
FPP - Frontend                  # missing type suffix
VPS Postgres - Backup           # type suffix should be Push (type), not Backup (subject)
VPS Postgres Backup - Push      # parent group already says VPS, prefix is noise
FPP - DB Backup                 # missing type suffix
```

## Renames

Rename existing monitors via the Uptime Kuma API (`api.edit_monitor(id, name=new_name)`) — this preserves heartbeat history. Then update `monitors.yaml` to match. **Never** rely on sync's create+delete-orphan path for renames, that wipes history.

Reference snippet (run on homelab so it can hit `localhost:3010`):

```python
# ssh homelab "cd ~/homelab && op run --env-file=.env.tpl -- uptime-kuma/.venv/bin/python <<'PY'
import os
from uptime_kuma_api import UptimeKumaApi
api = UptimeKumaApi('http://localhost:3010')
api.login('jkrumm', os.environ['UPTIME_KUMA_PASSWORD'])
by_name = {m['name']: m for m in api.get_monitors()}
for old, new in [('OldName','NewName')]:
    api.edit_monitor(by_name[old]['id'], name=new)
api.disconnect()
# PY"
```

## Type caveats

Two monitor types are *not* fully managed by `sync.py`. Editing them in YAML alone won't change live state — you must touch the UI:

- **`type: mysql` / `postgres` / `redis` / `mongodb` / `mssql`** — `sync.py` calls `[SKIP-DB]` for these once the monitor exists, so connection details (host, port, user, password, query, SSL) live only in the Kuma UI. This keeps secrets out of git. The YAML entry exists only so the monitor isn't reported as an orphan.
- **`type: push`** — usually `maxretries: 1` with `retry_interval` ≤ 3600; the exceptions (`Software Factory - Push`, `MacMini Drift - Push`, `MacMini Secret Seed - Push`, `Restic Check Weekly - Push`, `Restic Read Check - Push`, `Restic Restore Drill - Push` 0; `Home Line - Watchdog` 2) are commented in `monitors.yaml` (time-to-DOWN is `interval + maxretries × retry_interval`, so the file default of 3 makes every push alert 4× later than its interval claims). sync.py CAN create these (proven 2026-07-28: it created `MacMini Collie - Push`, id=205, against Uptime Kuma 2.x — despite an older belief that `uptime-kuma-api` 1.2.1 couldn't). After creating, fetch the push token without a browser: `api.get_monitor(id)["pushToken"]`, push URL is `http://localhost:3010/api/push/<token>` (externally `https://uptime.jkrumm.com/api/push/<token>`). Store the URL where the consuming script expects it (1Password or a chmod-600 file), never in git.

When adding either type, leave a comment in `monitors.yaml` pointing to the 1Password path that holds the relevant secret/URL.

## Validation before commit

After editing `monitors.yaml`:

1. Every entry under `monitors:` that has no `type: group` must have a ` - <Type>` suffix matching the table above (`Home Line - Watchdog` is the exception), and the suffix must agree with the entry's `type:` field.
2. Run `make uk-dry-run`. A run that failed prints nothing a filter would know, so check its exit code first, then read the lines:

   ```bash
   make uk-dry-run > /tmp/uk-dry-run.log 2>&1; echo "rc=$?"
   grep -E "CREATE|ORPHANS|UPDATE|NOTIFY-DRIFT|ERROR" /tmp/uk-dry-run.log
   ```

   Anything but `rc=0` means nothing was checked: read the log. With `rc=0`:

   - `[CREATE]` on a name you didn't add → drift (likely a UI rename); reconcile YAML before syncing.
   - `[ORPHANS]` → live monitor missing from YAML; either re-add it or delete it deliberately with `make uk-delete-orphans`.
   - `[UPDATE]` / `[NOTIFY-DRIFT]` on a monitor you didn't edit → live state differs from YAML; applying overwrites it.
   - `[ERROR]` → param shape mismatch; fix YAML, never let sync swallow it.

3. Apply with `make uk-sync` (which `git pull`s on homelab first).
