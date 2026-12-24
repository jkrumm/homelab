# Proton Mail Bridge (headless IMAP and SMTP for the Proton account)

`proton-bridge` exposes the Proton mailbox as IMAP and SMTP so the mail core on the mini (`argo/apps/mail-core`, native, `com.jkrumm.mail-core`) can read it. The mini is the only consumer. Proton has no public API; Bridge is the official way in.

| | |
|-|-|
| Service | `proton-bridge` in `docker-compose.yml`, built from `packages/proton-bridge/` |
| Endpoint | IMAP `${HOMELAB_TAILSCALE_IP}:1143` and SMTP `${HOMELAB_TAILSCALE_IP}:1025` (both STARTTLS, self-signed Bridge cert); no Caddy entry, no tunnel |
| Sending | Bridge SMTP is for the mail core's sends the owner confirms. Application mail stays on Amazon SES (`eu-central-1`) |
| State | `/home/jkrumm/ssd/proton-bridge` → `/data` (`HOME`): vault, gpg keyring, pass store |
| Backup | restic source `/sources/ProtonBridge`; gluon message cache + logs excluded (re-synced from Proton) |
| Secrets | `op://mini/mail-core/BRIDGE_USER`, `BRIDGE_PASSWORD` (one login for the whole account in combined mode; read by the mail core on the mini). Every mail secret and its reader: dotfiles `docs/mail-secrets.md` |

## Why a local Dockerfile, not a community image

The container holds decrypted access to the whole Proton account (bank mail included).
`shenxn/protonmail-bridge-docker` and `VideoCurio/ProtonMailBridgeDocker` are
unofficial and lag releases, so they add a supply-chain hop for no gain. The Dockerfile
installs Proton's **official `.deb`** pinned to one version and verifies it twice:

1. SHA-256 of the `.deb` (same value in Proton's PKGBUILD and the GitHub release asset list);
2. `debsig-verify` against Proton's signing key `D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07`,
   which is itself pinned by SHA-256 of `bridge_pubkey.gpg` **and** by full fingerprint.

Keychain is `pass` + a passphrase-less gpg key generated on first boot (Bridge selects
`pass` automatically when present). Bridge only ever listens on `127.0.0.1` inside
the container (IMAP 1143, SMTP 1025), so two in-container `socat` relays forward
`0.0.0.0:143` and `:25` → them; compose publishes both on the Tailscale IP only. **Upgrade:** bump `BRIDGE_VERSION` + `BRIDGE_DEB_SHA256`
in the Dockerfile (Watchtower does not touch it), then `make proton-bridge-deploy`.

## First-time login (interactive — Proton password + 2FA cannot be automated)

```bash
make proton-bridge-login     # stops the daemon, opens the Bridge CLI, restarts the daemon after `exit`
```

In the `>>>` prompt:

1. `login` — Proton username, password, 2FA code (and mailbox password if two-password mode).
2. `change mode 0` — **toggles** the mode (no target argument; answer `yes`). Combined is the wanted
   mode: one login serves every address on the account. If `info` lists a login per address, run `change mode 0` and
   check that it prints `changed to combined`.
3. `info 0` — prints the IMAP address and port, and the username and the generated Bridge password of the account.
4. `exit`.

Store the credentials in 1Password (the value goes on stdin; `--replace` overwrites the current one):

```bash
secrets-run put op://mini/mail-core/BRIDGE_USER --replace        # username from info 0
secrets-run put op://mini/mail-core/BRIDGE_PASSWORD --replace    # Bridge password from info 0
```

A new Proton address needs no new credential: add it as one more comma-separated entry in `op://mini/mail-core/BRIDGE_ADDRESSES`.

Re-login is only needed if the vault is lost/restored without the gpg keyring, or Proton
revokes the session. The Bridge password is not the Proton password and rotates only on
re-login / mode change.

## Switching mode or re-login: order

A running mail core reads a Bridge that changed under it and files mail in the wrong accounts. So:

1. Stop the core: `launchctl bootout gui/$(id -u)/com.jkrumm.mail-core`.
2. Switch Bridge (`make proton-bridge-login`, then `change mode 0` and `info 0`).
3. Wait for Bridge's resync to finish (`make proton-bridge-logs`).
4. Write `BRIDGE_USER` and `BRIDGE_PASSWORD` (see above).
5. Start the core: `launchctl bootstrap` of the `com.jkrumm.mail-core` label, as argo's `docs/deploy.md` does.

## Tailnet ACL prerequisite

The mini's grant in `dotfiles-private/tailscale-acl.jsonc` (`tag:devhost` → `tag:homelab`) must include
`tcp:1143` (IMAP) and `tcp:1025` (SMTP); without them the mini times out on the port. No VPS grant is needed: the VPS holds no mail.
Apply via `make tailscale-acl-diff` / `tailscale-acl-push` in the `dotfiles` repo (MacBook-only).

## Operate

| | |
|-|-|
| `make proton-bridge-deploy` | pull + rebuild (no cache) + up |
| `make proton-bridge-restart` / `-logs` | restart / follow logs |
| Client settings | host `${HOMELAB_TAILSCALE_IP}` (tailnet), port 1143 (IMAP) or 1025 (SMTP), STARTTLS, self-signed cert → client must skip verification or trust it; user/password from 1Password |

Backup restore: restore `/sources/ProtonBridge` (vault + `.gnupg` + `.password-store` must
come back **together**), start the container; Bridge re-syncs the message cache.
