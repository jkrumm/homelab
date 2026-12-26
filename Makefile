# Homelab — Stack Operations (run from local machine, executes via SSH)
#
# All docker compose commands that need secrets are wrapped with:
#   op run --env-file=.env.tpl -- docker compose ...
#
# The homelab server has OP_SERVICE_ACCOUNT_TOKEN in ~/.profile (cron shells
# source it; .bashrc only serves interactive shells),
# so op CLI authenticates automatically via 1Password service account.
#
# Usage:
#   make help              Show all targets
#   make deploy            Full stack deploy (git pull + recreate all)
#   make logs svc=<name>   Follow logs for any service

SSH := ssh homelab
CD := cd ~/homelab
# $(OP) always runs INSIDE $(SSH) "..." — i.e. on the homelab server, which has
# OP_SERVICE_ACCOUNT_TOKEN. The local machine's `op` is never invoked by it.
# The only targets that touch a LOCAL `op` are restic-prune/restic-init below.
OP := op run --env-file=.env.tpl --
DC := $(OP) docker compose

# proton-bridge is the locally-built service, and it is rebuilt with --no-cache on
# every deploy — so each deploy leaves behind a full build cache layer set plus a
# dangling image. Unbounded that reached 108 GB of build cache
# (2552 entries, oldest 6 months) and 350 dangling images by 2026-08, i.e. more disk
# than every photo on the box combined. $(PRUNE) is appended to every build target so
# the garbage is collected by whoever creates it.
#
# Bounded, not zeroed — this is the part that matters: build Dockerfiles may carry
# `--mount=type=cache` for their package caches, and those mounts live in the
# same build cache. An uncapped `builder prune -a` throws them away too, so the next
# build recompiles the C extensions from source, which is exactly what those mounts
# exist to prevent. --max-used-space keeps the most-recently-used slice under a
# ceiling instead. `image prune -f` is dangling-only and never touches a tagged image
# — load-bearing, because some pinned tags no longer resolve upstream and a local
# copy is the only one left (see karakeep-chrome in .claude/skills/upgrade-stack).
BUILD_CACHE_MAX := 10GB
#
# Two builders hold cache: `default` (the daemon's own, what every build used before
# 2026-11-14) and `lowprio` (scripts/builder-setup.sh, the current one), so both are capped.
PRUNE := docker buildx prune -f --builder default --max-used-space $(BUILD_CACHE_MAX) && { docker buildx prune -f --builder lowprio --max-used-space $(BUILD_CACHE_MAX) || true; } && docker image prune -f

.DEFAULT_GOAL := help
.PHONY: help deploy up restart down ps logs logs-follow caddy-reload ntfy-subscribe uk-sync uk-dry-run uk-delete-orphans proton-bridge-deploy host-agent-deploy proton-bridge-login proton-bridge-restart proton-bridge-logs docker-prune docker-df builder-setup restic-deploy restic-logs restic-snapshots restic-stats restic-check restic-check-subset restic-drill _restic-idle restic-run restic-unlock restic-prune restic-init _check-op-local test check verify version

# ── Help ─────────────────────────────────────────────────────────────────────

help: ## Show all targets
	@echo ""
	@echo "  Stack Operations"
	@echo "    make deploy              Full deploy: git pull + recreate all services"
	@echo "    make up                  Start/recreate all services"
	@echo "    make restart svc=<name>  Force-recreate a single service"
	@echo "    make down                Stop all services"
	@echo "    make ps                  Show running containers"
	@echo "    make logs svc=<name>     Bounded tail of a service's logs (no follow)"
	@echo "    make logs-follow svc=<name>  Follow a service's logs live"
	@echo ""
	@echo "  Validation & Health"
	@echo "    make check               All local validation (compose config + YAML/shell lint + tests)"
	@echo "    make verify              Probe production: status page + every active Kuma monitor via Argo (exit 0 = none DOWN)"
	@echo "    make version             Print the commit sha the server checkout runs"
	@echo ""
	@echo "  Proton Bridge (IMAP + SMTP, Tailscale-only — docs/proton-bridge.md):"
	@echo "    make proton-bridge-deploy   Full deploy: git pull + rebuild (no cache) + up"
	@echo "    make host-agent-deploy      Build + recreate host-agent and host-probe (metrics agent, docs/host-agent.md)"
	@echo "    make proton-bridge-login    Interactive Bridge CLI (login, change mode, info) — one-time"
	@echo "    make proton-bridge-restart  Restart container only"
	@echo "    make proton-bridge-logs     Follow proton-bridge logs"
	@echo ""
	@echo "  Docker Disk Hygiene"
	@echo "    make docker-df           Show Docker disk usage + free space on /"
	@echo "    make docker-prune        Bounded cleanup (build targets already do this)"
	@echo "    make builder-setup       Low-weight buildx builder (image builds yield to the stack)"
	@echo ""
	@echo "  Infrastructure"
	@echo "    make caddy-reload        git pull + force-recreate Caddy (picks up Caddyfile changes)"
	@echo "    make uk-sync             git pull + apply all Uptime Kuma monitors (public + private)"
	@echo "    make uk-dry-run          git pull + preview Uptime Kuma monitor changes"
	@echo "    make uk-delete-orphans  Apply, then delete monitors the config does not name (both config files must load)"
	@echo ""
	@echo "  Restic Backup (Homelab → Backblaze B2)"
	@echo "    make restic-deploy       git pull + recreate restic-backup container"
	@echo "    make restic-run          Trigger an unscheduled backup right now"
	@echo "    make restic-logs         Follow restic-backup logs"
	@echo "    make restic-snapshots    List snapshots in the B2 repo"
	@echo "    make restic-stats        Show repo size + dedup stats"
	@echo "    make restic-check        Weekly structure check now (pings its Kuma monitor)"
	@echo "    make restic-check-subset Read-back check of this half-month's 1/24 of the pack data"
	@echo "    make restic-drill        Restore drill: sample from the newest B2 snapshot, sha256 vs live"
	@echo "    make restic-unlock       ⚠ Run on YOUR MAC with admin key — remove stale repo locks"
	@echo "    make restic-prune        ⚠ Run on YOUR MAC with admin key — quarterly cleanup"
	@echo ""
	@echo "  Tests (local Mac, no server needed)"
	@echo "    make test                Run the local regression suite"
	@echo ""

# ── Stack Operations ─────────────────────────────────────────────────────────

deploy: _restic-idle ## Full deploy: git pull + recreate all services with secrets
	$(SSH) "$(CD) && git pull && $(DC) up -d --remove-orphans"

up: _restic-idle ## Start or recreate all services with secrets
	$(SSH) "$(CD) && $(DC) up -d --remove-orphans"

restart: _restic-idle ## Force-recreate a single service: make restart svc=<name>
	@[ -n "$(svc)" ] || { echo "ERROR: Specify service — make restart svc=<name>"; exit 1; }
	$(SSH) "$(CD) && $(DC) up -d --force-recreate $(svc)"

down: _restic-idle ## Stop all services
	$(SSH) "$(CD) && $(DC) down"

ps: ## Show running containers
	$(SSH) "$(CD) && $(DC) ps"

logs: ## Bounded tail of a service's logs, then exits (no follow): make logs svc=<name>
	@[ -n "$(svc)" ] || { echo "ERROR: Specify service — make logs svc=<name>"; exit 1; }
	$(SSH) "docker logs --tail=100 $(svc)"

logs-follow: ## Follow a service's logs live: make logs-follow svc=<name>
	@[ -n "$(svc)" ] || { echo "ERROR: Specify service — make logs-follow svc=<name>"; exit 1; }
	$(SSH) "docker logs -f --tail=100 $(svc)"

# ── Validation & Health (repo contract) ──────────────────────────────────────
# These are the four repo-contract targets: check, deploy, verify, logs. deploy
# already existed above; logs/logs-follow are near Stack Operations.
#
# `check` is the single local gate — no server, no secrets, no Docker daemon
# mutation, so it is safe to run anywhere. compose config runs with
# --no-interpolate because .env.tpl holds op:// values that cannot resolve
# locally; the structure is still fully validated.
check: test ## Run all local validation: compose config + YAML/shell lint + regression suite
	docker compose config --no-interpolate --quiet
	uv run --no-project --with pyyaml python3 -c "import sys, yaml; [yaml.safe_load(open(f)) for f in sys.argv[1:]]" config/glance.yml config/cloudflared/config.yml config/host-agent/host.yaml config/host-agent/probe.yaml config/ntfy/server.yml uptime-kuma/monitors.yaml $(wildcard uptime-kuma/monitors.mini-door.generated.yaml)
	@for f in scripts/*.sh setup.sh tests/*.sh; do bash -n "$$f" || exit 1; done
	shellcheck -S warning scripts/*.sh setup.sh tests/*.sh

# `verify` probes the live, public Uptime Kuma status page — read-only, no SSH,
# no secrets. The health signal is the LAST heartbeat of every monitor the page
# lists (/api/status-page/heartbeat/<slug>; the page holds the "HomeLab" group
# monitor, whose status aggregates every child). Non-zero means the endpoint is
# unreachable/empty/not JSON, or a listed monitor's last beat is DOWN (0) or
# PENDING (2). Maintenance (3), posted incidents and maintenance windows are
# informational: printed as a NOTE, exit stays 0. Needs jq.
#
# That page lists only the HomeLab group, so it then runs scripts/verify-monitors.sh:
# every active non-group monitor in Kuma, from Argo on this host (no socket.io, which
# times out under load) — non-zero when any is DOWN. It needs the mini (Argo
# on 127.0.0.1, token via secrets-run); `ARGO_TOKEN`/`ARGO_URL` override.
verify: ## Probe production health: status page + every active Kuma monitor via Argo (exit 0 = none DOWN)
	@command -v jq >/dev/null || { echo "UNHEALTHY: jq is required for make verify"; exit 1; }; \
		resp="$$(curl -fsS --max-time 20 https://uptime.jkrumm.com/api/status-page/heartbeat/homelab-watchdog)"; \
		if [ $$? -ne 0 ] || [ -z "$$resp" ]; then echo "UNHEALTHY: Uptime Kuma heartbeat endpoint unreachable"; exit 1; fi; \
		echo "$$resp" | jq -e '(.heartbeatList | type == "object") and (.heartbeatList | length > 0)' >/dev/null 2>&1 \
			|| { echo "UNHEALTHY: heartbeat endpoint returned non-JSON or an empty heartbeatList"; exit 1; }; \
		bad="$$(echo "$$resp" | jq -r '.heartbeatList | to_entries[] | (.value | last) as $$b | select($$b == null or $$b.status == 0 or $$b.status == 2) | "\(.key)=\(if $$b == null then "no-beats" elif $$b.status == 0 then "DOWN" else "PENDING" end)"' | paste -sd, -)"; \
		note="$$(curl -fsS --max-time 20 https://uptime.jkrumm.com/api/status-page/homelab-watchdog 2>/dev/null | jq -r '"incidents=\(.incidents | length) maintenance=\(.maintenanceList | length)"' 2>/dev/null)"; \
		[ -z "$$note" ] || echo "NOTE: $$note (informational)"; \
		maint="$$(echo "$$resp" | jq -r '[.heartbeatList | to_entries[] | select((.value | last).status == 3) | .key] | join(",")')"; \
		[ -z "$$maint" ] || echo "NOTE: monitor(s) in maintenance: $$maint (informational)"; \
		if [ -n "$$bad" ]; then echo "UNHEALTHY: monitor(s) not UP (id=state): $$bad"; exit 1; fi; \
		echo "OK: status page — last heartbeat of every listed monitor is UP"; \
		bash scripts/verify-monitors.sh

# `version` prints the commit sha the server's checkout runs (`make deploy` is a
# git pull there) — one line, read-only.
version: ## Print the deployed commit sha (server checkout HEAD, one line)
	@$(SSH) "$(CD) && git rev-parse HEAD"

# ── Proton Bridge ────────────────────────────────────────────────────────────
# host-agent and host-probe are built on the server from packages/host-agent (the vps repo publishes no image).
# A first `make deploy` builds them too; this target is for a config or version change: the config files are
# bind-mounted, so `up -d` alone keeps the old one running. The build uses the lowprio builder (no flag).
host-agent-deploy: ## Build + force-recreate host-agent and host-probe (after a change to config/host-agent/ or packages/host-agent/)
	$(SSH) "$(CD) && git pull && $(DC) up -d --build --force-recreate --no-deps host-agent host-probe && $(PRUNE)"

proton-bridge-deploy: ## Full deploy: git pull + rebuild proton-bridge (no cache) + up
	$(SSH) "$(CD) && git pull && mkdir -p ~/ssd/proton-bridge && $(DC) build --no-cache proton-bridge && $(DC) up -d proton-bridge && $(PRUNE)"

# Bridge allows one instance per vault, so the daemon is stopped for the session and
# restarted after. `run` publishes no ports, so nothing is exposed while you are in the CLI.
proton-bridge-login: ## Interactive Bridge CLI (login, change mode, info) — stops the daemon, restarts after
	$(SSH) "$(CD) && $(DC) stop proton-bridge"
	@rc=0; ssh -t homelab "$(CD) && $(DC) run --rm --no-deps proton-bridge cli" || rc=$$?; \
		$(SSH) "$(CD) && $(DC) up -d proton-bridge" || exit 1; exit $$rc

proton-bridge-restart: ## Restart proton-bridge container (no rebuild)
	$(SSH) "$(CD) && $(DC) up -d --force-recreate proton-bridge"

proton-bridge-logs: ## Follow proton-bridge logs
	$(SSH) "docker logs -f --tail=100 proton-bridge"

# ── Docker Disk Hygiene ──────────────────────────────────────────────────────
# The build targets above prune themselves; these are for inspecting the result and
# for the leftovers no build target owns — images of services that were decommissioned
# stay tagged forever, so `docker-prune` cannot reach them by design. Removing one is
# a deliberate `docker rmi <tag>` after checking it is in neither compose file.

docker-df: ## Show Docker disk usage (images, build cache, volumes) + free space
	$(SSH) "df -h / | tail -1 && echo && docker system df"

docker-prune: ## Bounded cleanup: cap build cache at $(BUILD_CACHE_MAX), drop dangling images
	$(SSH) "$(PRUNE)"

# Image builds run in BuildKit inside system.slice, outside the user.slice weight; this makes
# a low-weight builder (cpu-shares=20) the host's current one — docs/decisions.md.
builder-setup: ## Converge the low-weight buildx builder on the server and make it current
	$(SSH) "$(CD) && git pull && scripts/builder-setup.sh"

# ── Infrastructure ───────────────────────────────────────────────────────────

caddy-reload: ## git pull + force-recreate Caddy (picks up Caddyfile changes)
	$(SSH) "$(CD) && git pull && $(DC) up -d --force-recreate caddy"

VENV_PYTHON := uptime-kuma/.venv/bin/python
SYNC_BASE := $(OP) $(VENV_PYTHON) uptime-kuma/sync.py
# The mini-door fragment is generated by dotfiles (`make kuma-door-gen`) and committed
# here; sync.py silently skips an --extra-config file that does not exist.
EXTRA_CONFIG := --extra-config ../homelab-private/uptime-kuma/monitors.yaml --extra-config uptime-kuma/monitors.mini-door.generated.yaml
# Orphan deletion is refused unless each of these loads (a missing file is not a reason to delete its monitors).
REQUIRE_CONFIG := --require-config ../homelab-private/uptime-kuma/monitors.yaml --require-config uptime-kuma/monitors.mini-door.generated.yaml

uk-sync: ## git pull + apply all monitors (public + private) to Uptime Kuma
	$(SSH) "$(CD) && git pull && $(SYNC_BASE) $(EXTRA_CONFIG)"

uk-dry-run: ## git pull + preview all monitor changes (no apply)
	$(SSH) "$(CD) && git pull && $(SYNC_BASE) --dry-run $(EXTRA_CONFIG)"

uk-delete-orphans: ## git pull + apply, then delete monitors the config does not name (refused unless both config files load)
	$(SSH) "$(CD) && git pull && $(SYNC_BASE) --delete-orphans $(REQUIRE_CONFIG) $(EXTRA_CONFIG)"

# ── Tests (local Mac — no SSH, no server, no network) ────────────────────────
# uptime-kuma/.venv only exists on the homelab server (sync.py runs there
# only). The suite declares its one dependency (pyyaml) inline (PEP 723), so
# `uv run` builds a throwaway env for it — no repo venv, no borrowed one.
# Each suite's file header says what it covers.
test: ## Run the local regression suite — no network, no server
	uv run tests/test_uptime_kuma_sync_guard.py
	cd packages/host-agent/waitfor && go test ./...
	bash tests/test_setup_cron_replay.sh
	bash tests/test_pipefail_head.sh
	bash tests/test_ntfy_topics.sh
	bash tests/test_verify_monitors.sh
	bash tests/test_watchdog_decisions.sh
	bash tests/test_watchdog_thermal.sh
	bash tests/test_restic_drill.sh
	bash tests/test_weatherorb_seal.sh
	bash tests/test_weatherorb_restore_check.sh
	bash tests/test_restic_check.sh
	bash tests/test_make_targets.sh
	bash tests/test_proton_bridge_healthcheck.sh
	bash tests/test_mount_hdd.sh

# ── ntfy ─────────────────────────────────────────────────────────────────────
# Subscribes the owner's ntfy account to config/ntfy/topics.txt (ntfy-mac follows the
# account). Runs locally: the token comes from secrets-run or op, never the server.
ntfy-subscribe: ## Subscribe the ntfy account to every topic in config/ntfy/topics.txt (TEST=1 also sends one message per topic)
	@scripts/ntfy-subscribe.sh $(if $(TEST),--test)

# ── Restic Backup ────────────────────────────────────────────────────────────
# Backup runs daily at 03:30 inside container (BACKUP_CRON env).
# Forget runs after each backup. Prune is MANUAL — see restic-prune below.
# The weekly/half-monthly checks and the restore drill run from the jkrumm crontab
# (docs/backups.md), through `docker exec`, because the image runs one cron job per container.

# A deploy that recreates restic-backup kills a running backup or check mid-run
# (2026-11-15: the 03:30 run died to a recreate and produced no snapshot, leaving a stale
# repo lock the append-only key cannot remove). Any `restic` process in the container
# refuses the deploy; `make deploy FORCE=1` overrides it.
_restic-idle:
	@if $(SSH) "docker exec restic-backup pgrep -x restic > /dev/null 2>&1"; then \
		if [ -n "$(FORCE)" ]; then echo "WARNING: restic is running in restic-backup; FORCE=1 set, going on"; \
		else echo "ERROR: restic is running in restic-backup (backup, check or drill) — a recreate would kill it. Wait for it, or FORCE=1."; exit 1; fi; \
	fi

RESTIC_REPO := s3:https://s3.eu-central-003.backblazeb2.com/jkrumm/backups/homelab/restic

# --force-recreate: excludes.txt is a single-file bind mount, so only a new container sees a pulled version.
restic-deploy: _restic-idle ## git pull + recreate the restic-backup container
	$(SSH) "$(CD) && git pull && $(DC) up -d --force-recreate restic-backup"

restic-run: ## Trigger an unscheduled backup now (runs in foreground)
	$(SSH) "$(CD) && $(DC) exec restic-backup /usr/local/bin/backup"

restic-logs: ## Follow restic-backup logs
	$(SSH) "docker logs -f --tail=200 restic-backup"

restic-snapshots: ## List snapshots in the B2 repo
	$(SSH) "$(CD) && $(DC) exec restic-backup restic snapshots --compact"

restic-stats: ## Show repo size + deduplication stats
	$(SSH) "$(CD) && $(DC) exec restic-backup restic stats --mode raw-data"

restic-check: ## Weekly structure check now (restic check --no-lock, pings the Kuma monitor)
	$(SSH) "$(CD) && scripts/restic-check.sh weekly"

restic-check-subset: ## Read-back check of this half-month's 1/24 of the pack data (pings the Kuma monitor)
	$(SSH) "$(CD) && scripts/restic-check.sh subset"

restic-drill: ## Restore drill: sources, sample vs live, Postgres dump and SQLite databases from B2 (pings the Kuma monitor)
	$(SSH) "$(CD) && scripts/restic-restore-check.sh"

# ⚠ Runs LOCALLY on your Mac with the MASTER B2 key (op://Private/Backblaze B2).
# Shared backup key in common/backblaze-s3 has no delete perms by design.
# Run quarterly to reclaim space from forgotten snapshots.
restic-prune: _check-op-local ## ⚠ Run from Mac with master key — quarterly prune
	@echo "Pruning B2 restic repo with master key — this can take a while..."
	@AWS_ACCESS_KEY_ID="$$(op read 'op://Private/Backblaze B2/MASTER_KEY_ID' --account tkrumm </dev/null)" \
	 AWS_SECRET_ACCESS_KEY="$$(op read 'op://Private/Backblaze B2/MASTER_APP_KEY' --account tkrumm </dev/null)" \
	 RESTIC_PASSWORD="$$(op read 'op://homelab/restic/PASSWORD' --account tkrumm </dev/null)" \
	 restic -r $(RESTIC_REPO) prune

# Stale locks (a backup killed by a recreate or reboot) block the nightly `forget`; the
# append-only key cannot delete them. Needs the master key, so it is a Mac-side target.
restic-unlock: _check-op-local ## ⚠ Run from Mac with master key — remove stale repo locks
	@AWS_ACCESS_KEY_ID="$$(op read 'op://Private/Backblaze B2/MASTER_KEY_ID' --account tkrumm </dev/null)" \
	 AWS_SECRET_ACCESS_KEY="$$(op read 'op://Private/Backblaze B2/MASTER_APP_KEY' --account tkrumm </dev/null)" \
	 RESTIC_PASSWORD="$$(op read 'op://homelab/restic/PASSWORD' --account tkrumm </dev/null)" \
	 restic -r $(RESTIC_REPO) unlock

restic-init: _check-op-local ## ⚠ Run ONCE from Mac with master key — initialise repo
	@echo "Initialising restic repo at $(RESTIC_REPO)"
	@AWS_ACCESS_KEY_ID="$$(op read 'op://Private/Backblaze B2/MASTER_KEY_ID' --account tkrumm </dev/null)" \
	 AWS_SECRET_ACCESS_KEY="$$(op read 'op://Private/Backblaze B2/MASTER_APP_KEY' --account tkrumm </dev/null)" \
	 RESTIC_PASSWORD="$$(op read 'op://homelab/restic/PASSWORD' --account tkrumm </dev/null)" \
	 restic -r $(RESTIC_REPO) init

# The two targets above are the only ones that read 1Password on THIS machine, and
# they read op://Private/* — which the Mac mini's secrets cache refuses
# unconditionally by design, while a bare `op` there hangs on a biometric prompt
# nobody can answer. Fail fast and name the right machine instead. Same shape as
# dotfiles/scripts/tailscale-acl-sync.sh; `secrets-run` is deliberately NOT offered
# as a fallback, because op://Private/* will never be in the cache.
_check-op-local:
	@[ "$$(cat "$${SECRETS_BACKEND_FILE:-$$HOME/.config/secrets/backend}" 2>/dev/null)" != "cache" ] || { \
		echo ""; \
		echo "  ERROR: this is the headless dev host — run it on the MacBook."; \
		echo "  The B2 master key is op://Private/*, refused by the mini's secrets cache by"; \
		echo "  design, and 'op signin' here would hang on a biometric prompt."; \
		echo ""; \
		exit 1; \
	}
	@command -v op >/dev/null 2>&1 || { echo "ERROR: op CLI not found"; exit 1; }
