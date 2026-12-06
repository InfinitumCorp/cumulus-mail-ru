# cumulus-mail-ru

Cumulus://Mail in Russia, by **Infinitum Corporation®**. This repo holds only what is specific to the Russia
copy: server setup, Postfix, TLS, backups and checks. The app is `apps/cumulus-mail` in
[InfinitumCorp/infinitum-nexus](https://github.com/InfinitumCorp/infinitum-nexus), pinned by commit in
`site.env`. No secrets are in this repo.

## What runs where

| | |
|---|---|
| Server | `cumulus-mail-russia`, Yandex Cloud, Ubuntu 24.04, 2 vCPU / 4 GB / 20 GB SSD, `infinitum-product-sg` |
| Web | `https://ru.mail.cumuluscloud.app` (on the `cumulus-mail` client's allow-list), `cumulus-mail.service` on `127.0.0.1:3010` behind nginx |
| Sign-in | Cumulus ID Russia, `https://ru-id.cumuluscloud.app` |
| Addresses | `name@ru.cumuluscloud.app` (`MAIL_DOMAIN`), MX `mx.ru.mail.cumuluscloud.app` |
| Mail in | Postfix on 25 → OpenDKIM + OpenDMARC → `postfix-deliver.ts` → Mail on `127.0.0.1:3011` |
| Mail out | Mail → SMTP relay on 587 (`SMTP_HOST`; Yandex Cloud blocks port 25 out) |
| Off | Billing (`MAIL_BILLING=off`), FIRM Wallet (`MAIL_WALLET=off`), AI, social sign-in |
| Data | `/var/lib/cumulus-mail`, sealed nightly with inf512-v1 (AES-256-GCM) into `/var/backups/cumulus-mail/data-*.tgz.inf5` (7 kept), plus the daily disk snapshots |

## Deploy or upgrade

```bash
# bump SHA in site.env to a newer infinitum-nexus main commit, then:
bash scripts/deploy.sh
bash scripts/check.sh
```

`deploy.sh` pipes `site.env` and `scripts/setup.sh` to the server over SSH, with retries. The server downloads
the pinned commit and installs only Mail's packages. `setup.sh` is safe to re-run. Until the DNS records exist
it serves HTTP 503 (never mail in the clear); the next run gets the certificate and switches to HTTPS.

## First time

1. The server needs a public IP, and port 25 in from anywhere in its security group (mail servers on the
   internet deliver to it).
2. DNS (Cloudflare, DNS only): `A ru.mail.cumuluscloud.app` and `A mx.ru.mail.cumuluscloud.app` → the IP;
   `MX ru.cumuluscloud.app` → `mx.ru.mail.cumuluscloud.app`; SPF `TXT ru.cumuluscloud.app` naming the relay;
   the relay's DKIM record; `TXT _dmarc.ru.cumuluscloud.app` `v=DMARC1; p=quarantine`.
3. A relay account (a Russian SMTP provider on 587). Put `SMTP_HOST` and `SMTP_USER` in `site.env`, and the
   password in `/etc/cumulus-mail/smtp.password` on the server (root-only, by hand over SSH).
4. `bash scripts/deploy.sh`, twice (HTTP, then HTTPS after DNS).
5. Send a test message from outside and check it shows as verified; reply to check the relay.

## Backups and their key

Nightly copies are envelope-encrypted (inf512-v1, AES-256-GCM; see `SECURITY-ENCRYPTION.md`). The
master key lives in `/etc/cumulus-mail/inf512.master` on the server, created on first deploy —
keep an off-box copy: without it the `.tgz.inf5` backups cannot be opened. To restore one:
`node /opt/cumulus-mail/inf512/scripts/inf512-backup.mjs open data-YYYYMMDD.tgz.inf5 out.tgz /etc/cumulus-mail/inf512.master`.

## Open questions

- The mail domain. `ru.cumuluscloud.app` keeps Russian mailboxes apart from `cumuluscloud.app`, whose MX is
  Cloudflare. Cumulus ID Russia's own root domain is still `cumuluscloud.app`; check the address shown at
  sign-in matches before launch.
- The wallet switch is in [InfinitumCorp/infinitum-nexus#351](https://github.com/InfinitumCorp/infinitum-nexus/pull/351).
  Bump `SHA` past it so the FIRM Wallet is really off.
