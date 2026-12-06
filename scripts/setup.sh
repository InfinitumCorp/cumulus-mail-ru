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
