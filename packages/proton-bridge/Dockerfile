# syntax=docker/dockerfile:1
# Official Proton Mail Bridge, headless. Installs Proton's own signed .deb (never a
# third-party image — this container holds decrypted access to a whole Proton account).
# Trust chain: pinned SHA-256 of the .deb (matches Proton's PKGBUILD + GitHub release
# asset list) AND debsig-verify against Proton's signing key, itself pinned by SHA-256
# and full fingerprint. Bump = new BRIDGE_VERSION + BRIDGE_DEB_SHA256 together.
FROM debian:bookworm-slim

ARG BRIDGE_VERSION=3.27.1
ARG BRIDGE_DEB_SHA256=d69eab5674335a41428bf77bde6a9f85667867e2083205625a710f6948e54d86
ARG BRIDGE_KEY_SHA256=d5279ed2dc52ffad8875569df0bcca45bd7448bf737fe79722762337e204c221
ARG BRIDGE_KEY_FPR=D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07

COPY bridge.pol /tmp/bridge.pol

# gnupg + pass stay: first-boot keychain generation happens at runtime.
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates curl gnupg debsig-verify pass socat procps \
  && cd /tmp \
  && curl -fsSLO https://proton.me/download/bridge/bridge_pubkey.gpg \
  && echo "${BRIDGE_KEY_SHA256}  bridge_pubkey.gpg" | sha256sum -c - \
  && [ "$(gpg --show-keys --with-colons bridge_pubkey.gpg | awk -F: '/^fpr/{print $10; exit}')" = "${BRIDGE_KEY_FPR}" ] \
  && mkdir -p /usr/share/debsig/keyrings/E2C75D68E6234B07 /etc/debsig/policies/E2C75D68E6234B07 \
  && gpg --dearmor < bridge_pubkey.gpg > /usr/share/debsig/keyrings/E2C75D68E6234B07/debsig.gpg \
  && mv bridge.pol /etc/debsig/policies/E2C75D68E6234B07/bridge.pol \
  && DEB="protonmail-bridge_${BRIDGE_VERSION}-1_amd64.deb" \
  && curl -fsSLO "https://proton.me/download/bridge/${DEB}" \
  && echo "${BRIDGE_DEB_SHA256}  ${DEB}" | sha256sum -c - \
  && debsig-verify "${DEB}" \
  && apt-get install -y --no-install-recommends "./${DEB}" \
  && apt-get purge -y --auto-remove debsig-verify curl \
  && rm -rf /var/lib/apt/lists/* /tmp/*

RUN useradd -u 1000 -m -d /data bridge
COPY entrypoint.sh /entrypoint.sh
RUN chmod 0755 /entrypoint.sh

USER bridge
ENV HOME=/data GNUPGHOME=/data/.gnupg
# socat relays: Bridge only ever listens on 127.0.0.1 (IMAP 1143, SMTP 1025), so relay
# 0.0.0.0:143 and :25 -> them.
EXPOSE 25 143

# One match per socat listener and one for Bridge. The brackets keep `pgrep -f` from matching the
# shell that runs this check, whose command line holds the patterns.
HEALTHCHECK --interval=60s --timeout=5s --start-period=30s --retries=3 \
  CMD pgrep -f 'TCP-LISTEN:14[3],' >/dev/null && pgrep -f 'TCP-LISTEN:2[5],' >/dev/null && pgrep -f 'bridg[e]' >/dev/null || exit 1

ENTRYPOINT ["/entrypoint.sh"]
CMD ["daemon"]
