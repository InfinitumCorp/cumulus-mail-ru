#!/bin/bash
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

# Nightly copy of the data directory (the 00:00 UTC disk snapshot then carries it). 7 kept, root-only.
sudo tee /etc/systemd/system/cumulus-mail-backup.service >/dev/null <<'EOF'
[Unit]
Description=Cumulus://Mail (Russia) data copy

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'tar -czf /var/backups/cumulus-mail/data-$(date -u +%%Y%%m%%d).tgz -C /var/lib cumulus-mail && chmod 600 /var/backups/cumulus-mail/data-*.tgz && find /var/backups/cumulus-mail -name "data-*.tgz" -mtime +7 -delete'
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
