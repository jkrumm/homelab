# ntfy topics

Every machine alert, notice and report reaches the owner through the self-hosted,
tailnet-only ntfy server (`config/ntfy/server.yml`). Slack is retired as a sender
(Issue 173 for this repo, Issue 249 for the rest). One token (`op://common/ntfy/TOKEN`) publishes to every
topic: `POST <base-url>/<topic>`, body is the text, header `Authorization: Bearer <token>`,
optional `Title`, `Priority`, `Tags`. The base URL is `base-url` in `config/ntfy/server.yml`.

Topics are named by who reads them and how fast. The set is small on purpose: a new
topic needs a reader who would act differently on it. `config/ntfy/topics.txt` is the list;
`tests/test_ntfy_topics.sh` fails when it and this table differ.

## Topics

| Topic | Reader's question | Priority | Publishers |
|-|-|-|-|
| `alerts` | Is something broken that I should look at? | 5 down, 4 up/warn, 3 digest | Uptime Kuma (provider `ntfy - Alerts`, 5 on DOWN / 4 on UP), HyperDX alerts and background-job failures, the homelab watchdog (4 when a line carries 🚨, else 3), including its CPU temperature alert with hysteresis. To move: homelab-private scripts (`lib.sh` `notify`, `vpn-watchdog.sh`, `vpn-cycle.sh`) and torrent-app system alerts, WeatherOrb warden |
| `watchdog` | Did a scheduled audit find drift, with nothing down? | 2-3, never above 3 | Audits and self-heal digests: Hermes brain drift audit and other agent audits, restore-check results. The homelab watchdog's own findings stay on `alerts` |
| `updates` | What changed on my machines? | 3, none for routine | Watchtower (`updates?title=Watchtower`), RollHook deploys, finished long jobs (podcast episode) |
| `media` | Is something ready to watch, or a tracker obligation due? | 3, 4 for a seed obligation at risk | homelab-private torrent-app (downloads ready, library events, seed obligations); the arr and Jellyfin stack has no notifier of its own |
| `briefings` | What is the digest of my agents and projects? | 2-3 | Hermes scheduled reports (project narratives, usage weekly, morning briefing, evening report when un-paused), the agents overview |
| `factory` | Does the software factory need me? | 3 notice, 4-5 ask | The software factory (asks, notices, Kuma door) |
| `home` | Something at home worth a nudge | 3 | Home automations (morning greeting, window-open hint) |
| `models` | A new big model is out | 3 | modelpick (after its 06:00 refresh) |

Priority 4 and 5 are for what needs the owner now; the Mac client keeps those until dismissed.

## Kuma alert routing

Factory first (owner decision 2026-11-07): an Uptime Kuma alert posts to the software
factory's door (provider `Factory door`) and to nobody else, so the owner is not paged
while a lead is already on it. The factory's 30-minute rule forwards an alert it has not
solved to `factory` (priority 4-5); a routed alert that heals inside the window pages no one.
A monitor with no route in the factory still files an Issue after 10 minutes.

An alert the software factory's door misses is sent again while the monitor stays down, because every DOWN monitor except the watchers repeats (`resend_hours: 6` in `monitors.yaml`). Uptime Kuma posts once per change of state and only logs a failure, so the repeat arrives after at most about six hours or one interval, whichever is longer, and the factory counts it on the open Issue. Pause a monitor meant to stay down, or it files again after each quiet period.

The exceptions watch the factory itself. A dead factory cannot page for itself, so these keep
the direct `alerts` page (provider `ntfy - Alerts`) next to the door:

| Watcher | Watches |
|-|-|
| `Software Factory - Push` | The factory's own verdict: the tick advanced and the queue moved within 30 minutes |
| `MacMini Dev Host - Push` | The mini itself: herdr-core, sshd, tailscaled, the boot path |
| `MacMini Door - HTTP` | The mini's Kuma door (`:8795/healthz`) answering: DOWN after about 3 to 4 minutes unreachable or starved (interval 60, 2 retries at 60 s) |
| `Home Line - Push` | The home internet line (linewatch on the mini): the factory sits behind that line, so the door cannot carry this alert |
| `Home Line - Watchdog` | linewatch watchdog out of ladder or latched: same reason, it fires during a home-line outage |

`MacMini Door - HTTP` is the fast page: the push monitor above needs about 20 minutes to
reach DOWN. A planned reboot pages it once and the message says "unreachable", where the
dev-host reboot push says "rebooted"; the UP follows when the door is back.

`settings.watchers` in `uptime-kuma/monitors.yaml` is the table's source; `make test` fails when
the two differ, and `sync.py` aborts when a watcher matches no monitor. Every other leaf carries
the door provider only (`settings.direct_notifications` names the providers that leaves lose).
`make uk-dry-run` prints `[NOTIFY-DRIFT]` for each live monitor whose providers differ from
this routing; `make uk-sync` converges them. Groups never notify.

## Subscribe list

The same eight names on both clients, no wildcard, on the one ntfy server:

```
alerts  watchdog  updates  media  briefings  factory  home  models
```

- **Mac (ntfy-mac):** subscribed by config. `make ntfy-subscribe` subscribes the owner's
  ntfy account server-side; ntfy-mac reads `/v1/account` every 30 minutes and picks
  the topics up with no step on the Mac.
- **iPhone (ntfy app):** the iOS app has no account sync, so each name is added once by
  hand: *Subscribe to topic*, pick the self-hosted server, enter the name. Queue item:
  `make human-queue` in the dotfiles repo lists it.

`make ntfy-subscribe` is idempotent and safe to repeat; `scripts/ntfy-subscribe.sh --test`
also publishes one priority-2 message per topic, which is how a new topic is proven.

## Adding a topic

1. Add the name to `config/ntfy/topics.txt` and a row above.
2. `make test`, deploy, `make ntfy-subscribe`.
3. Add it on the iPhone.
