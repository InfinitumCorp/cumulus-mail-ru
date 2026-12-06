#!/bin/bash
# shellcheck disable=SC2015  # ok/no only print, so "A && ok || no" is fine here
# Live checks from outside: web app over HTTPS, HTTP -> HTTPS, headers, wallet and billing off, MX record.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
. ./site.env
fail=0
ok() { echo "ok   $*"; }
no() { echo "FAIL $*"; fail=1; }
code() { curl -s -o /dev/null -m 20 -w '%{http_code}' "$@"; }
[ "$(code "https://$HOST/")" = 200 ] && ok "home 200" || no "home"
[ "$(code "http://$HOST/")" = 301 ] && ok "http 301" || no "http redirect"
h=$(curl -sI -m 20 "https://$HOST/")
grep -qi '^strict-transport-security' <<<"$h" && ok hsts || no hsts
grep -qi '^x-content-type-options: nosniff' <<<"$h" && ok nosniff || no nosniff
[ "$(code "https://$HOST/api/billing/me")" = 404 ] && ok "billing off" || no "billing should be off"
[ "$(code "https://$HOST/api/wallet")" = 404 ] && ok "wallet off" || echo "warn wallet answers (needs infinitum-nexus with MAIL_WALLET)"
issuer=$(curl -s -m 20 "https://$HOST/api/auth/issuer")
grep -q "${CID_ISSUER#https://}" <<<"$issuer" && ok "issuer $CID_ISSUER" || no "issuer: $issuer"
mx=$(dig +short MX "$MAIL_DOMAIN" 2>/dev/null)
grep -q "$MX_HOST" <<<"$mx" && ok "MX $MAIL_DOMAIN -> $MX_HOST" || no "MX for $MAIL_DOMAIN: ${mx:-none}"
# inf512-v1: the newest nightly backup must be an INF5 envelope, not a plain tarball.
if latest=$(curl -fsS -m 20 "https://$HOST/api/backup-latest" 2>/dev/null) && grep -q '"exists":true' <<<"$latest"; then
  grep -q '"inf512":true' <<<"$latest" && ok "nightly backup sealed (inf512-v1)" \
    || no "nightly backup is not INF5-sealed: $latest"
else
  echo "warn cannot verify backup sealing from here (no /api/backup-latest or app older than it)"
fi
exit $fail
