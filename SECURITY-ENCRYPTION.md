# Security: encryption at rest (inf512-v1) in cumulus-mail-ru

**There is no "AES-512".** This repo uses **inf512-v1** — *512-bit key material*: a 512-bit master
key driving AES-256-GCM with HKDF-SHA-512 (the reference library's record/token profile). Envelope
format, primitives and known-answer vectors come from `InfinitumCorp/infinitum-crypto@6d7b775`,
vendored **byte-identical** in `third_party/inf512-v1/` (see `third_party/UPSTREAM.md`). The INF5
envelope bytes are frozen; nothing here changes them.

## What is covered

**Nightly backups of `/var/lib/cumulus-mail`** — the mailbox messages, Drive files and account keys
this server holds, captured in one sealed artifact. `scripts/setup.sh` installs
`/etc/systemd/system/cumulus-mail-backup.service`, which at 23:30 UTC tars the data directory to a
temp file and seals it **before it lands** in `/var/backups/cumulus-mail` as
`data-YYYYMMDD.tgz.inf5`:

- AES-256-GCM; subkey = HKDF-SHA-512(master, salt, info), fresh 32-byte salt + 12-byte nonce per envelope;
- AAD binds the frozen 8-byte header and the info string
  (`infoString("cumulus-mail", "backup", "nightly")`);
- tampering any byte fails GCM authentication: the backup job exits nonzero, no plaintext written.

## Master key

- `/etc/cumulus-mail/inf512.master`: 64 random bytes (`openssl rand -hex 64`), mode 0600, root-only.
  Created once by `scripts/setup.sh`; `INF512_MASTER_KEY` from the deploy environment overrides it
  (set it in your shell when running `deploy.sh`, never in `site.env` or git).
- Only root reads it, only while sealing a backup. It never leaves the machine except by your own hand.
- Rotation: write a new key file, run one manual restore-and-reseal pass for existing envelopes with
  their old key (it is gone from the box after you remove it), then remove the old file. New backups
  pick up the new key automatically. There is no automated rotation; keep a copy of the current key
  somewhere safe off-box — without it the backups are unrecoverable bytes.

## Migration / fallback semantics

- Existing plaintext tarballs stay readable on disk until they age out of the 7-copy window; no
  rewrite was done. Every backup created after deploy is sealed.
- If the master key file is missing at backup time, that night's tarball is written unencrypted with
  one loud WARNING line — matching the inf512 rule "no master key configured = no behaviour change".
  `setup.sh` always provisions the key, so this is a repair path, not the norm.

## Testing / verification

- `node scripts/inf512-test.mjs` — 18 cases: known-answer vectors for sha512 / HMAC-SHA-512 /
  HKDF-SHA-512 / GCM / XTS / Argon2id from the shared vector file, round-trip through the real
  helper subprocess exactly as systemd invokes it, tamper/wrong-key/wrong-info negatives,
  fresh-salt check, base64 key path, `migrateToGcm` semantics, and node.ts/web.ts envelope parity.
  CI runs it (.github/workflows/check.yml job `inf512`) along with a strict typecheck of the vendored
  sources and a drift guard proving the payload embedded in `setup.sh` matches `third_party/`.

## What is deliberately NOT covered

- **The live data directory itself.** `/var/lib/cumulus-mail` files are the app's business
  (apps/cumulus-mail in infinitum-nexus); they are plaintext on disk here, protected by mode 0700,
  systemd hardening (ProtectSystem=strict) and disk snapshots. Encrypting app-owned data happens in
  that repo, not in setup scripts.
- **Transport**: TLS via Let's Encrypt/nginx and Postfix SMTP covers the wire; not re-summarized here.
- **Secret files** `/etc/cumulus-mail/{inbound.token,smtp.password}`: separately access-controlled,
  not envelope-encrypted (they would need a key location that defeats the purpose or another secret).
- **Searchable fields, mailbox indexes, metadata**: GCM hides content but not length; a snapshot's
  exact size stays visible to anyone who can list the backup directory.
- **Rollback/reorder attacks on whole backup files**: each daily envelope authenticates independently;
  an attacker with disk access could substitute an older valid envelope. Mitigate by keeping key +
  snapshot manifests off-box.
- **XTS.** Files/volumes run through stock tooling, not sector-addressable volumes, so this repo uses
  the GCM record profile exclusively. XTS+HMAC remains available in the vendored library if volume
  encryption is ever added.
