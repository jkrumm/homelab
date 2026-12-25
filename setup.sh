#!/bin/bash

# --------------------------------------------------
# HomeLab Server Initial Setup
# --------------------------------------------------
# Run as root on a fresh Ubuntu 24.04 server.
# Safe to re-run: idempotent checks for all components.
#
# Installs: Docker, Tailscale, 1Password CLI, git, jq, sqlite3, fail2ban
# Configures: UFW (Tailscale-aware), SSH hardening, sysctl,
#             unattended-upgrades, watchdog cron, log rotation
#
# After this script completes, manually:
#   1. tailscale up --ssh --advertise-tags=tag:homelab
#   2. Add OP_SERVICE_ACCOUNT_TOKEN to /home/jkrumm/.profile (outside the
#      BASH_VERSION guard) AND to /root/.profile — cron shells read no profile,
#      so that is the only way the watchdog's `op read` gets a credential
#      (docs/decisions.md -> 1Password CLI in cron shells)
#   3. cd ~/homelab && op run --env-file=.env.tpl -- docker compose up -d
# --------------------------------------------------

set -euo pipefail

USERNAME="jkrumm"
USER_HOME="/home/$USERNAME"

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run the script with sudo or as root."
  exit 1
fi

# --------------------------------------------------
# System update
# --------------------------------------------------
echo "=== Updating system ==="
apt update
# First run only (marker: the unattended-upgrades drop-in written below). On a
# configured box `apt upgrade` would also bump the Docker packages that are
# deliberately upgraded by hand, so re-runs need SETUP_APT_UPGRADE=1.
if [ "${SETUP_APT_UPGRADE:-0}" = "1" ] || [ ! -f /etc/apt/apt.conf.d/50unattended-upgrades-local ]; then
  apt upgrade -y
else
  echo "Skipping apt upgrade (box already set up; SETUP_APT_UPGRADE=1 to force)"
fi

# --------------------------------------------------
# Essential packages
# --------------------------------------------------
echo "=== Installing essential packages ==="
apt install -y curl git jq sqlite3 ufw fail2ban unattended-upgrades

# --------------------------------------------------
# Docker Engine (includes Compose v2 plugin)
# --------------------------------------------------
if ! command -v docker &>/dev/null; then
  echo "=== Installing Docker Engine ==="
  curl -fsSL https://get.docker.com -o get-docker.sh
  sh get-docker.sh
  rm get-docker.sh
  usermod -aG docker "$USERNAME"
  echo "User $USERNAME added to docker group (re-login required)"
else
  echo "Docker is already installed: $(docker --version)"
fi

# Verify Compose v2 plugin
if docker compose version &>/dev/null; then
  echo "Docker Compose plugin: $(docker compose version)"
else
  echo "WARNING: Docker Compose plugin not found. Install manually."
fi

# --------------------------------------------------
# Tailscale
# --------------------------------------------------
if ! command -v tailscale &>/dev/null; then
  echo "=== Installing Tailscale ==="
  curl -fsSL https://tailscale.com/install.sh | sh
  echo ""
  echo ">>> Tailscale installed. After this script completes, run:"
  echo ">>>   sudo tailscale up --ssh --advertise-tags=tag:homelab"
  echo ""
else
  echo "Tailscale is already installed: $(tailscale version)"
fi

# Docker waits for the Tailscale IP (rationale in the drop-in itself).
install -D -m 644 "$USER_HOME/homelab/config/systemd/docker-after-tailscale.conf" \
  /etc/systemd/system/docker.service.d/10-after-tailscale.conf
systemctl daemon-reload
echo "Docker ordered after Tailscale (drop-in 10-after-tailscale.conf)"

# SSH-session jobs (user.slice) yield CPU/disk to the containers (system.slice); nice does
# not cross cgroups (rationale in the drop-in itself).
install -D -m 644 "$USER_HOME/homelab/config/systemd/user-slice-batch.conf" \
  /etc/systemd/system/user.slice.d/50-batch-weight.conf
systemctl daemon-reload
echo "user.slice weight lowered (drop-in 50-batch-weight.conf)"

# Image builds run in BuildKit in system.slice, outside the user.slice weight: a low-weight
# builder is the user's current one (rationale in the script header). Not fatal: a fresh
# install needs a re-login before the user is in the docker group.
runuser -u "$USERNAME" -- env HOME="$USER_HOME" "$USER_HOME/homelab/scripts/builder-setup.sh" \
  || echo "builder-setup skipped — run 'make builder-setup' after re-login"

# /mnt/hdd mounted before Docker (README -> Reusing an Existing Encrypted HDD). Enabled,
# not started: a fresh box has no encrypted partition yet.
install -m 755 "$USER_HOME/homelab/scripts/mount_hdd.sh" /usr/local/bin/mount_hdd.sh
install -m 644 "$USER_HOME/homelab/config/systemd/mount-hdd.service" /etc/systemd/system/mount-hdd.service
systemctl daemon-reload
systemctl enable mount-hdd.service

# WeatherOrb archive WORM: seal settled files (rationale in the script header).
for unit in weatherorb-archive-seal.service weatherorb-archive-seal.timer; do
  install -D -m 644 "$USER_HOME/homelab/config/systemd/$unit" "/etc/systemd/system/$unit"
done
systemctl daemon-reload
systemctl enable --now weatherorb-archive-seal.timer
echo "WeatherOrb archive seal timer enabled"

# Package power cap (rationale in the unit) and the unattended-upgrades reboot time.
"$USER_HOME/homelab/scripts/host-tuning.sh"

# --------------------------------------------------
# 1Password CLI
# --------------------------------------------------
if ! command -v op &>/dev/null; then
  echo "=== Installing 1Password CLI ==="
  curl -sS https://downloads.1password.com/linux/keys/1password.asc | \
    gpg --dearmor -o /usr/share/keyrings/1password-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/1password-archive-keyring.gpg] https://downloads.1password.com/linux/debian/$(dpkg --print-architecture) stable main" | \
    tee /etc/apt/sources.list.d/1password.list
  apt-get update && apt-get install -y 1password-cli
  echo ""
  echo ">>> 1Password CLI installed. Add OP_SERVICE_ACCOUNT_TOKEN to"
  echo ">>> /home/$USERNAME/.profile (outside the BASH_VERSION guard) and to"
  echo ">>> /root/.profile — cron shells read no profile on their own."
  echo ">>> See docs/decisions.md -> 1Password CLI in cron shells"
  echo ""
else
  echo "1Password CLI is already installed: $(op --version)"
fi

# --------------------------------------------------
# SSH key for user (bootstrap only — Tailscale SSH is primary auth)
# --------------------------------------------------
echo "=== Configuring SSH key ==="
SSH_DIR="$USER_HOME/.ssh"
AUTHORIZED_KEYS="$SSH_DIR/authorized_keys"

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"
touch "$AUTHORIZED_KEYS"
chmod 600 "$AUTHORIZED_KEYS"
chown -R "$USERNAME:$USERNAME" "$SSH_DIR"

# Fetch current public keys from GitHub (bootstrap access before Tailscale SSH is active)
if curl -fsSL --max-time 10 "https://github.com/${USERNAME}.keys" >> "$AUTHORIZED_KEYS" 2>/dev/null; then
  sort -u "$AUTHORIZED_KEYS" -o "$AUTHORIZED_KEYS"
  echo "SSH keys fetched from GitHub"
else
  echo "Warning: Could not fetch SSH keys from GitHub. Add manually to $AUTHORIZED_KEYS"
fi
# Note: once Tailscale SSH is active (step 1 post-script), authorized_keys is not used.

# --------------------------------------------------
# SSH hardening (drop-in config)
# --------------------------------------------------
echo "=== Hardening SSH ==="

# Remove cloud-init override that sets PasswordAuthentication yes
rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf

cat > /etc/ssh/sshd_config.d/99-hardening.conf <<'SSH_CONF'
PermitRootLogin no
PasswordAuthentication no
MaxAuthTries 3
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
ClientAliveInterval 300
ClientAliveCountMax 2
SSH_CONF

# Validate sshd config before restarting
if sshd -t; then
  systemctl reload ssh
  echo "SSH hardened and reloaded"
else
  echo "ERROR: sshd config validation failed! Removing drop-in."
  rm /etc/ssh/sshd_config.d/99-hardening.conf
  exit 1
fi

# --------------------------------------------------
# UFW (Tailscale-aware firewall)
# --------------------------------------------------
echo "=== Configuring UFW ==="

# No `ufw --force reset`: every command below is idempotent (existing rules are
# skipped), so a re-run never drops the firewall, even briefly. Rules removed from
# this script must be deleted by hand (`ufw delete`).
ufw default deny incoming
ufw default allow outgoing

# SSH: allow from Tailscale CGNAT range only
ufw allow from 100.64.0.0/10 to any port 22 proto tcp comment 'SSH via Tailscale'

# Samba: allow from Tailscale CGNAT range only. Defence in depth — Docker-published
# ports bypass UFW; the real guard is samba publishing 445 on the Tailscale IP only.
ufw allow from 100.64.0.0/10 to any port 445 proto tcp comment 'Samba SMB via Tailscale'

# Deny these ports from all other sources
ufw deny 22/tcp
ufw deny 445/tcp

ufw --force enable
echo "UFW configured (SSH + Samba restricted to Tailscale)"

# --------------------------------------------------
# Fail2Ban
# --------------------------------------------------
echo "=== Configuring Fail2Ban ==="
systemctl enable fail2ban
systemctl start fail2ban

# --------------------------------------------------
# Sysctl hardening
# --------------------------------------------------
echo "=== Applying sysctl hardening ==="
cat > /etc/sysctl.d/99-hardening.conf <<'SYSCTL'
# Network hardening
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1

# Keep ip_forward enabled (Docker needs it)
net.ipv4.ip_forward = 1

# Kernel hardening
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = 2
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
SYSCTL

sysctl --system >/dev/null 2>&1
echo "Sysctl hardening applied"

# --------------------------------------------------
# Unattended-upgrades (blacklist Docker packages)
# --------------------------------------------------
echo "=== Configuring unattended-upgrades ==="
cat > /etc/apt/apt.conf.d/50unattended-upgrades-local <<'UNATTENDED'
// Blacklist Docker packages from auto-upgrade (manual upgrade only)
Unattended-Upgrade::Package-Blacklist {
    "docker-ce";
    "docker-ce-cli";
    "containerd.io";
    "docker-buildx-plugin";
    "docker-compose-plugin";
};

// Auto-reboot at 05:30 (after restic 03:30, before Watchtower 06:00) if kernel update requires it
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "05:30";
UNATTENDED

echo "Unattended-upgrades configured (Docker blacklisted, auto-reboot at 05:30)"


# --------------------------------------------------
# Watchdog cron job
# --------------------------------------------------
echo "=== Setting up watchdog ==="
WATCHDOG_SCRIPT="$USER_HOME/homelab/scripts/homelab_watchdog.sh"
# `. /root/.profile` first: the watchdog does `op read` at runtime and cron's `sh`
# reads no profile on its own. The `[ -r ]` guard is load-bearing
# (docs/decisions.md -> 1Password CLI in cron shells).
# Shape matches README -> "Install the cron job".
CRON_ENTRY="*/10 * * * * [ -r /root/.profile ] && . /root/.profile; $WATCHDOG_SCRIPT >> /var/log/homelab_watchdog.log 2>&1"
CRON_BACKUP="/root/crontab.backup"

# The one check that actually proves root's *cron* shell reaches 1Password. It is
# run in the closing summary below and quoted verbatim in README and
# docs/decisions.md. `env -i` because the token has to come from /root/.profile —
# run in the invoking shell, an inherited OP_SERVICE_ACCOUNT_TOKEN would pass a
# check that cron itself fails. PATH is set explicitly because `env -i` clears it
# and `op` is at /usr/bin/op; without it the check fails closed. The profile is
# sourced under `sh`, matching cron, so a token parked behind a BASH_VERSION
# guard behaves here exactly as it does from cron — i.e. not at all.
ROOT_OP_CHECK='env -i HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin sh -c ". /root/.profile && op whoami"'

# Ensure watchdog script is executable
if [ -f "$WATCHDOG_SCRIPT" ]; then
  chmod +x "$WATCHDOG_SCRIPT"
fi

# Root's cron shell reads no profile, so the watchdog reaches 1Password only if
# root's own profile carries the token — and nothing else in this repo writes it.
# Create the file when absent so the guard above has something to read; the token
# itself is a secret no installer can fill in (see the verification summary below).
if [ ! -f /root/.profile ]; then
  # umask 077 so the file is created 0600 — never world-readable, since the token
  # the user pastes in below is a secret.
  ( umask 077; cat > /root/.profile <<'PROFILE'
# Read by the watchdog cron line (docs/decisions.md -> 1Password CLI in cron shells).
# Export the service-account token below — without it the watchdog only repairs locally and
# cannot alert, because its ntfy token is itself read through `op`.
PROFILE
  )
  echo "Created /root/.profile — export OP_SERVICE_ACCOUNT_TOKEN in it"
fi

# Read the current crontab once, before writing anything back. The invariant is
# that this script never rewrites a crontab it has not successfully read: the
# write below replaces the whole spool file, so mistaking a failed read for an
# empty crontab is exactly the wipe this block exists to prevent. `crontab -l`
# fails both for "no crontab yet" and for a spool it cannot read at all, and only
# the first is safe to treat as empty — so stderr and the exit status are both
# captured, and anything that is not `no crontab for` stops the script. `grep -v`
# likewise exits non-zero once it has removed every line, hence the `|| true`.
# Keyed on the script path rather than `homelab_watchdog` so a line that merely
# names the log file survives; `-F` because the path is not a pattern.
CRON_ERR="$(mktemp)"
CRON_STATUS=0
CRON_CURRENT="$(crontab -l 2>"$CRON_ERR")" || CRON_STATUS=$?
if [ "$CRON_STATUS" -ne 0 ] && ! grep -qF 'no crontab for' "$CRON_ERR"; then
  cat "$CRON_ERR" >&2
  rm -f "$CRON_ERR"
  echo "ERROR: root's crontab could not be read — refusing to rewrite it." >&2
  exit 1
fi
rm -f "$CRON_ERR"

CRON_KEPT="$(printf '%s\n' "$CRON_CURRENT" | grep -vF "$WATCHDOG_SCRIPT" || true)"

# No-op only when the crontab's watchdog lines are exactly CRON_ENTRY. Comparing
# the set of lines naming $WATCHDOG_SCRIPT — rather than asking whether CRON_ENTRY
# appears anywhere (`grep -qxF`) — is both order-independent (the entry may sit
# mid-crontab) and structural: a stale pre-guard line surviving next to the
# canonical one makes the set differ from CRON_ENTRY, so the rewrite below strips
# every watchdog line and appends CRON_ENTRY alone instead of leaving the
# duplicate in place. `grep -F` matches the fixed path; `|| true` because grep
# exits non-zero when no line names it.
CRON_WD_LINES="$(printf '%s\n' "$CRON_CURRENT" | grep -F "$WATCHDOG_SCRIPT" || true)"
if [ "$CRON_WD_LINES" = "$CRON_ENTRY" ]; then
  echo "Watchdog cron job already present (every 10 minutes)"
else
  # Keep the pre-rewrite crontab on disk — the write below replaces the whole spool
  # and the spool is not itself a backup. Refreshed on every real change so it is
  # always the immediate predecessor of the write, not the first-ever snapshot
  # (which goes stale once a later change happens). rm -f first inside the umask
  # subshell so a pre-existing backup is recreated 0600 rather than keeping whatever
  # wide mode it had.
  if [ -n "$CRON_CURRENT" ]; then
    ( umask 077; rm -f "$CRON_BACKUP"; printf '%s\n' "$CRON_CURRENT" > "$CRON_BACKUP" )
    echo "Previous crontab saved to $CRON_BACKUP"
  fi

  # Always write the whole crontab, keeping every unrelated line — never write
  # CRON_ENTRY alone, which would drop them. A host still carrying the pre-guard
  # shape has a line that does not match CRON_ENTRY, so this branch also migrates it.
  NEW_CRON="$( { [ -n "$CRON_KEPT" ] && printf '%s\n' "$CRON_KEPT"; printf '%s\n' "$CRON_ENTRY"; } )"
  printf '%s\n' "$NEW_CRON" | crontab -
  if [ -n "$CRON_CURRENT" ]; then
    echo "Watchdog cron job updated (every 10 minutes)"
  else
    echo "Watchdog cron job added (every 10 minutes)"
  fi
fi

# Create watchdog state directory (don't overwrite existing state)
mkdir -p /var/lib/homelab_watchdog
if [ ! -f /var/lib/homelab_watchdog/state ]; then
  echo "0" > /var/lib/homelab_watchdog/state
  echo "Watchdog state initialized to 0 (healthy)"
else
  echo "Watchdog state file exists (not overwriting): $(cat /var/lib/homelab_watchdog/state)"
fi

# --------------------------------------------------
# Log rotation for watchdog
# --------------------------------------------------
echo "=== Configuring log rotation ==="
cat > /etc/logrotate.d/homelab-watchdog <<'LOGROTATE'
/var/log/homelab_watchdog.log {
    weekly
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
LOGROTATE
echo "Watchdog log rotation configured (weekly, 4 rotations, compressed)"

# --------------------------------------------------
# Verification
# --------------------------------------------------
echo ""
echo "=== Verification ==="

echo -n "Docker: "
docker --version 2>/dev/null || echo "NOT INSTALLED"

echo -n "Docker Compose: "
docker compose version 2>/dev/null || echo "NOT INSTALLED"

echo -n "Tailscale: "
tailscale version 2>/dev/null || echo "NOT INSTALLED"

echo -n "1Password CLI: "
op --version 2>/dev/null || echo "NOT INSTALLED"

echo -n "UFW: "
ufw status | head -1

echo -n "Fail2Ban: "
systemctl is-active fail2ban

echo -n "SSH hardening: "
[ -f /etc/ssh/sshd_config.d/99-hardening.conf ] && echo "configured" || echo "NOT CONFIGURED"

echo -n "Sysctl hardening: "
[ -f /etc/sysctl.d/99-hardening.conf ] && echo "configured" || echo "NOT CONFIGURED"

echo -n "Unattended-upgrades: "
[ -f /etc/apt/apt.conf.d/50unattended-upgrades-local ] && echo "configured" || echo "NOT CONFIGURED"

echo -n "Watchdog cron: "
crontab -l 2>/dev/null | grep -F "$WATCHDOG_SCRIPT" > /dev/null && echo "active" || echo "NOT CONFIGURED"

echo -n "Watchdog credentials: "
# Authenticates rather than grepping /root/.profile for the export line: a token
# that is present but expired, revoked or quoted unparseably passes a grep and
# still leaves the watchdog unable to alert, reboot or run compose.
if [ -r /root/.profile ] && sh -c "$ROOT_OP_CHECK" >/dev/null 2>&1; then
  echo "configured"
else
  echo "NOT CONFIGURED — the watchdog repairs locally only and cannot alert;"
  echo "                     export OP_SERVICE_ACCOUNT_TOKEN in /root/.profile"
fi

echo -n "Log rotation: "
[ -f /etc/logrotate.d/homelab-watchdog ] && echo "configured" || echo "NOT CONFIGURED"


echo ""
echo "=== Setup complete ==="
echo ""
echo "Remaining manual steps:"
echo "  1. sudo tailscale up --ssh --advertise-tags=tag:homelab"
echo "  2. Add OP_SERVICE_ACCOUNT_TOKEN to /home/$USERNAME/.profile (outside the"
echo "     BASH_VERSION guard) and to /root/.profile — cron shells read no profile"
echo "     on their own, and .bashrc only serves interactive shells."
echo "     sudo $ROOT_OP_CHECK (verify root's access)"
echo "  3. cd ~/homelab && op run --env-file=.env.tpl -- docker compose up -d"
echo ""
