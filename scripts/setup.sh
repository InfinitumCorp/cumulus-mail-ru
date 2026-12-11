#!/bin/bash
# shellcheck disable=SC2034  # INF512_TGZ_B64 is consumed by this same script via sed, not as a var
# Cumulus://Mail in Russia on Yandex Cloud (cumulus-mail-russia, Ubuntu 24.04). Russian accounts'
# mailboxes, Drive files and keys live only on this server, under /var/lib/cumulus-mail.
# Runs apps/cumulus-mail from InfinitumCorp/infinitum-nexus in Node mode:
#   in:  Postfix on 25 -> OpenDKIM + OpenDMARC checks -> scripts/postfix-deliver.ts -> Mail (loopback)
#   out: Mail -> SMTP relay on 587 (Yandex Cloud blocks port 25 out)
# Billing and the FIRM Wallet are off; no AI keys; sign-in is Cumulus ID Russia.
# Run from the PC with scripts/deploy.sh (it prepends site.env). Re-runnable; bump SHA to upgrade.
set -euo pipefail
: "${NAME:?}" "${SHA:?}" "${HOST:?}" "${CID_ISSUER:?}" "${MAIL_DOMAIN:?}" "${MX_HOST:?}"
log() { echo "[$NAME] $*"; }
NODE_VERSION=v24.11.0
PNPM_VERSION=10.28.0
PORT=3010
INBOUND_PORT=3011
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

sudo DEBIAN_FRONTEND=noninteractive apt-get -qq update >/dev/null
# Postfix asks questions on install: answer them up front (Internet site, our MX name).
echo "postfix postfix/main_mailer_type select Internet Site" | sudo debconf-set-selections
echo "postfix postfix/mailname string $MX_HOST" | sudo debconf-set-selections
sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y nginx certbot xz-utils postfix opendkim opendmarc >/dev/null

# Node (official build, checksum-verified)
if [ "$(/usr/local/bin/node -v 2>/dev/null || true)" != "$NODE_VERSION" ]; then
  f="node-$NODE_VERSION-linux-x64.tar.xz"
  curl -fsSL -o "$TMP/$f" "https://nodejs.org/dist/$NODE_VERSION/$f"
  curl -fsSL -o "$TMP/SHASUMS256.txt" "https://nodejs.org/dist/$NODE_VERSION/SHASUMS256.txt"
  (cd "$TMP" && grep " $f\$" SHASUMS256.txt | sha256sum -c - >/dev/null)
  sudo tar -xJf "$TMP/$f" -C /usr/local --strip-components=1 --no-same-owner
fi
log "node $(/usr/local/bin/node -v)"

id cumulus-mail >/dev/null 2>&1 || sudo useradd --system --home-dir /var/lib/cumulus-mail --shell /usr/sbin/nologin cumulus-mail
sudo install -d -o cumulus-mail -g cumulus-mail -m 0700 /var/lib/cumulus-mail
sudo install -d -m 0755 /opt/cumulus-mail/releases /var/www/acme
sudo install -d -m 0750 -g cumulus-mail /etc/cumulus-mail
sudo install -d -m 0700 /var/backups/cumulus-mail

# Code: infinitum-nexus at the pinned commit, only what apps/cumulus-mail needs.
REL=/opt/cumulus-mail/releases/$SHA
if ! sudo test -f "$REL/apps/cumulus-mail/src/server.ts"; then
  sudo rm -rf "$REL.tmp"; sudo mkdir -p "$REL.tmp"
  curl -fsSL "https://codeload.github.com/InfinitumCorp/infinitum-nexus/tar.gz/$SHA" | sudo tar -xz --strip-components=1 -C "$REL.tmp" --no-same-owner
  (cd "$REL.tmp" && sudo env PATH="/usr/local/bin:$PATH" COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    npx -y "pnpm@$PNPM_VERSION" install --filter "@infinitum/cumulus-mail..." --frozen-lockfile --reporter=silent)
  sudo chown -R root:root "$REL.tmp"; sudo chmod -R a+rX,go-w "$REL.tmp"
  sudo mv "$REL.tmp" "$REL"
fi
sudo ln -sfn "$REL" /opt/cumulus-mail/current
# shellcheck disable=SC2012
ls -1dt /opt/cumulus-mail/releases/*/ | tail -n +4 | xargs -r sudo rm -rf
log "code $SHA"

# Inbound token (Postfix pipe -> Mail): made here once, readable by Mail and the pipe user only.
if ! sudo test -f /etc/cumulus-mail/inbound.token; then
  openssl rand -hex 32 | sudo tee /etc/cumulus-mail/inbound.token >/dev/null
fi
sudo chown root:cumulus-mail /etc/cumulus-mail/inbound.token
sudo chmod 640 /etc/cumulus-mail/inbound.token

# ---- inf512-v1 at-rest encryption -------------------------------------------
# Master key for envelope-encrypting backups (inf512-v1: AES-256-GCM under a
# 512-bit master key). Made here once (64 random bytes, hex); INF512_MASTER_KEY
# from the deploy environment overrides it if set. The file is root-only:
# root reads it when sealing backups, nothing else ever sees it.
INF512_DIR=/opt/cumulus-mail/inf512
sudo install -d -m 0700 "$INF512_DIR"
if [ -n "${INF512_MASTER_KEY:-}" ]; then
  printf '%s\n' "$INF512_MASTER_KEY" | sudo tee /etc/cumulus-mail/inf512.master >/dev/null
elif ! sudo test -f /etc/cumulus-mail/inf512.master; then
  openssl rand -hex 64 | sudo tee /etc/cumulus-mail/inf512.master >/dev/null
fi
sudo chown root:root /etc/cumulus-mail/inf512.master
sudo chmod 600 /etc/cumulus-mail/inf512.master
# Runtime sources + helper arrive embedded in this script (regenerate with
# scripts/make-payload.sh; CI checks they are in sync).
sudo rm -rf "$INF512_DIR.tmp"; sudo mkdir -p "$INF512_DIR.tmp"
sed -n '/^# INF512_PAYLOAD_START$/,/^# INF512_PAYLOAD_END$/p' "$0" \
  | sed '1d;$d; s/^INF512_TGZ_B64=//' | tr -d '\n' > "$TMP/inf512.b64"
[ -s "$TMP/inf512.b64" ] || { echo "[$NAME] INF512 payload missing from setup.sh" >&2; exit 1; }
base64 -d "$TMP/inf512.b64" | sudo tar -xz -C "$INF512_DIR.tmp" --no-same-owner
sudo chown -R root:root "$INF512_DIR.tmp"; sudo chmod -R go-w,go+rX "$INF512_DIR.tmp"
if sudo test -e "$INF512_DIR.new"; then sudo rm -rf "$INF512_DIR.new"; fi
sudo mv "$INF512_DIR.tmp" "$INF512_DIR.new"
if sudo test -d "$INF512_DIR"; then
  if sudo test -d "$INF512_DIR.old"; then sudo rm -rf "$INF512_DIR.old"; fi
  sudo mv "$INF512_DIR" "$INF512_DIR.old"
fi
sudo mv "$INF512_DIR.new" "$INF512_DIR"
if sudo test -d "$INF512_DIR.old"; then sudo rm -rf "$INF512_DIR.old"; fi
log "inf512 payload installed to $INF512_DIR"

# INF512_PAYLOAD_START
INF512_TGZ_B64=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
# INF512_PAYLOAD_END
# INF512_PAYLOAD_END

# Settings (no secrets). The relay password, if any, is in /etc/cumulus-mail/smtp.password (root-only),
# put there by hand over SSH; it is loaded into the service at start and never written to this file.
sudo tee /etc/cumulus-mail/env >/dev/null <<EOF
NODE_ENV=production
PORT=$PORT
MAIL_ORIGIN=https://$HOST
MAIL_DATA_DIR=/var/lib/cumulus-mail
CUMULUS_ID_ISSUER=$CID_ISSUER
CUMULUS_ROOT_DOMAIN=$MAIL_DOMAIN
CUMULUS_MAIL_HOST=$HOST
MAIL_BILLING=off
MAIL_WALLET=off
MAIL_INBOUND_PORT=$INBOUND_PORT
MAIL_INBOUND_TOKEN_FILE=/etc/cumulus-mail/inbound.token
MAIL_INBOUND_AUTHSERV_ID=$MX_HOST
MAIL_SMTP_HOST=${SMTP_HOST:-}
MAIL_SMTP_PORT=${SMTP_PORT:-587}
MAIL_SMTP_USER=${SMTP_USER:-}
MAIL_SMTP_HELO=$MX_HOST
EOF
sudo chmod 640 /etc/cumulus-mail/env
sudo chown root:cumulus-mail /etc/cumulus-mail/env
# Nothing may reach Claude or outside AI, search or social sign-in from this server.
for bad in ANTHROPIC_API_KEY OMNIROUTE_API_KEY OPENROUTER_API_KEY AI_API_KEY GROQ_API_KEY GOOGLE_CLIENT_SECRET GITHUB_CLIENT_SECRET MICROSOFT_CLIENT_SECRET REVENUE_CID_PARTNER_KEY; do
  if sudo grep -q "^$bad=" /etc/cumulus-mail/env; then echo "[$NAME] $bad must not be set on the Russia server" >&2; exit 1; fi
done

sudo tee /etc/systemd/system/cumulus-mail.service >/dev/null <<'EOF'
[Unit]
Description=Cumulus://Mail (Russia)
After=network-online.target
Wants=network-online.target

[Service]
User=cumulus-mail
Group=cumulus-mail
WorkingDirectory=/opt/cumulus-mail/current/apps/cumulus-mail
EnvironmentFile=/etc/cumulus-mail/env
ExecStartPre=+/bin/sh -c 'if [ -f /etc/cumulus-mail/smtp.password ]; then install -m 0400 -o cumulus-mail -g cumulus-mail /etc/cumulus-mail/smtp.password /run/cumulus-mail-smtp; else rm -f /run/cumulus-mail-smtp; fi'
ExecStart=/bin/sh -c 'if [ -f /run/cumulus-mail-smtp ]; then MAIL_SMTP_PASSWORD=$(cat /run/cumulus-mail-smtp); export MAIL_SMTP_PASSWORD; fi; exec /usr/local/bin/node --experimental-strip-types src/server.ts'
Restart=always
RestartSec=2
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/cumulus-mail
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

# Nightly ENCRYPTED copy of the data directory (the 00:00 UTC disk snapshot then
# carries it). 7 kept, root-only. Sealed with inf512-v1 (AES-256-GCM) under the
# master key; if the key file is missing the run falls back to an unencrypted
# tarball and says so once — the key is always provisioned by this script.
sudo tee /etc/systemd/system/cumulus-mail-backup.service >/dev/null <<'EOF'
[Unit]
Description=Cumulus://Mail (Russia) encrypted data copy (inf512-v1)

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'D=/var/backups/cumulus-mail; F=$D/data-$(date -u +%%Y%%m%%d); T=$(mktemp -d); tar -czf $T/plain.tgz -C /var/lib cumulus-mail && { if [ -f /etc/cumulus-mail/inf512.master ]; then node /opt/cumulus-mail/inf512/scripts/inf512-backup.mjs seal $T/plain.tgz $F.tgz.inf5 /etc/cumulus-mail/inf512.master && chmod 600 $F.tgz.inf5; else echo "[cumulus-mail-backup] WARNING: no inf512.master key file; writing an UNENCRYPTED backup"; mv $T/plain.tgz $F.tgz && chmod 600 $F.tgz; fi; } && rm -rf $T && find $D -name "data-*" -mtime +7 -delete'
EOF
sudo tee /etc/systemd/system/cumulus-mail-backup.timer >/dev/null <<'EOF'
[Unit]
Description=Nightly Cumulus://Mail (Russia) data copy

[Timer]
OnCalendar=*-*-* 23:30:00 UTC
Persistent=true

[Install]
WantedBy=timers.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now cumulus-mail-backup.timer >/dev/null 2>&1
sudo systemctl enable cumulus-mail >/dev/null 2>&1
sudo systemctl restart cumulus-mail
for _ in $(seq 1 60); do curl -fsS -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null && break; sleep 1; done
log "local /: $(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/")"
log "issuer: $(curl -s "http://127.0.0.1:$PORT/api/auth/issuer")"

# ---- Postfix in: mail for $MAIL_DOMAIN, checked by OpenDKIM and OpenDMARC, piped to Mail ----
# Port 25 must be open in the security group for mail to arrive; outbound mail never uses it.
sudo tee /etc/opendkim.conf >/dev/null <<EOF
Syslog yes
Mode v
Socket inet:8891@127.0.0.1
AuthservID $MX_HOST
EOF
sudo tee /etc/opendmarc.conf >/dev/null <<EOF
Syslog true
Socket inet:8893@127.0.0.1
AuthservID $MX_HOST
TrustedAuthservIDs $MX_HOST
SPFSelfValidate true
RejectFailures false
EOF
sudo systemctl enable --now opendkim opendmarc >/dev/null 2>&1
sudo systemctl restart opendkim opendmarc

CERT=/etc/letsencrypt/live/$HOST/fullchain.pem
sudo postconf -e \
  "myhostname = $MX_HOST" \
  "mydestination = localhost" \
  "inet_interfaces = all" \
  "relay_domains = $MAIL_DOMAIN" \
  "transport_maps = hash:/etc/postfix/transport" \
  "cumulus_destination_recipient_limit = 1" \
  "message_size_limit = 26214400" \
  "smtpd_milters = inet:127.0.0.1:8891, inet:127.0.0.1:8893" \
  'non_smtpd_milters = $smtpd_milters' \
  "milter_default_action = tempfail" \
  "header_checks = regexp:/etc/postfix/header_checks" \
  "smtpd_recipient_restrictions = permit_mynetworks, reject_unauth_destination" \
  "smtpd_banner = \$myhostname ESMTP" \
  "default_transport = error:outbound mail goes through Cumulus Mail's relay"
if sudo test -f "$CERT"; then
  sudo postconf -e "smtpd_tls_cert_file = $CERT" "smtpd_tls_key_file = /etc/letsencrypt/live/$HOST/privkey.pem" "smtpd_tls_security_level = may"
fi
echo "$MAIL_DOMAIN  cumulus:" | sudo tee /etc/postfix/transport >/dev/null
sudo postmap /etc/postfix/transport
# Strip any Authentication-Results a sender wrote with our id (the milters' own headers are not affected).
printf '/^Authentication-Results:\\s*%s\\b/  IGNORE\n' "${MX_HOST//./\\.}" | sudo tee /etc/postfix/header_checks >/dev/null
if ! sudo grep -q '^cumulus ' /etc/postfix/master.cf; then
  sudo tee -a /etc/postfix/master.cf >/dev/null <<EOF
cumulus unix - n n - - pipe flags=Rq user=cumulus-mail
  argv=/usr/local/bin/node --experimental-strip-types /opt/cumulus-mail/current/apps/cumulus-mail/scripts/postfix-deliver.ts --url http://127.0.0.1:$INBOUND_PORT/inbound --token-file /etc/cumulus-mail/inbound.token -- \${sender} \${recipient}
EOF
fi
sudo postfix check
sudo systemctl enable postfix >/dev/null 2>&1
sudo systemctl restart postfix
log "postfix: $(systemctl is-active postfix), opendkim: $(systemctl is-active opendkim), opendmarc: $(systemctl is-active opendmarc)"
[ -n "${SMTP_HOST:-}" ] || log "no SMTP relay set: mail to outside addresses stays queued until SMTP_HOST is set in site.env"

# ---- Web: nginx, HTTP until DNS points here, then Let's Encrypt for the web and MX names ----
MYIP=${SERVER_IP:-$(curl -fsS -m 5 -H 'Metadata-Flavor: Google' \
  http://169.254.169.254/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip || true)}
write_http() {
  local rest='return 503 "HTTPS is not set up yet\n";'
  # shellcheck disable=SC2016  # nginx variables, not shell ones
  sudo test -f "$CERT" && rest='return 301 https://$host$request_uri;'
  sudo tee /etc/nginx/sites-available/default >/dev/null <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    server_tokens off;
    location /.well-known/acme-challenge/ { root /var/www/acme; }
    location / { $rest }
}
EOF
  sudo nginx -t -q && sudo systemctl reload nginx
}
write_http
resolves() {
  for _ in 1 2 3 4 5; do
    [ -n "$MYIP" ] && [ "$(getent ahostsv4 "$1" | awk '{print $1; exit}')" = "$MYIP" ] && return 0
    sleep 3
  done
  return 1
}
if ! resolves "$HOST" || ! resolves "$MX_HOST"; then
  log "DNS for $HOST and $MX_HOST must point at ${MYIP:-this server}; HTTPS skipped (HTTP answers 503)"
  exit 0
fi
if ! sudo test -f "$CERT"; then
  sudo certbot certonly --webroot -w /var/www/acme -d "$HOST" -d "$MX_HOST" --non-interactive --agree-tos \
    --register-unsafely-without-email --quiet
fi
sudo tee "/etc/nginx/sites-available/$NAME" >/dev/null <<EOF
server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $HOST;
    server_tokens off;
    ssl_certificate     $CERT;
    ssl_certificate_key /etc/letsencrypt/live/$HOST/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    add_header Strict-Transport-Security "max-age=31536000" always;
    client_max_body_size 32M;
    location /inbound { return 404; }
    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
    }
}
EOF
sudo ln -sf "/etc/nginx/sites-available/$NAME" "/etc/nginx/sites-enabled/$NAME"
write_http
sudo postconf -e "smtpd_tls_cert_file = $CERT" "smtpd_tls_key_file = /etc/letsencrypt/live/$HOST/privkey.pem" "smtpd_tls_security_level = may"
sudo systemctl reload postfix
printf '#!/bin/sh\nsystemctl reload nginx\nsystemctl reload postfix\n' | sudo tee /etc/letsencrypt/renewal-hooks/deploy/reload.sh >/dev/null
sudo chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload.sh
log "https: $(curl -s -o /dev/null -w '%{http_code}' --resolve "$HOST:443:127.0.0.1" "https://$HOST/")"
