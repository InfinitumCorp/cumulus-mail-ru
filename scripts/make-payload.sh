#!/bin/bash
# Regenerate the INF512 payload embedded in scripts/setup.sh: a base64 tarball
# with the vendored inf512-v1 runtime (byte-identical to upstream) plus the
# backup seal/open helper. setup.sh unpacks it to /opt/cumulus-mail/inf512.
#
#   scripts/make-payload.sh          rewrite the payload line in scripts/setup.sh
#   scripts/make-payload.sh --check  exit 0 iff the embedded payload matches
#                                    what would be generated now (CI drift guard)
#
# Run from anywhere. Updates the line between INF512_PAYLOAD_START/END markers.
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
# Deterministic tar+gzip: fixed sort/mtime/owner and gzip -n (no timestamp in
# the gzip header) so the base64 is byte-identical whichever machine regenerates
# it (CI guards this with --check).
tar --sort=name --mtime='2026-01-01 00:00:00 UTC' --owner=0 --group=0 --numeric-owner \
  -cf - \
  third_party/inf512-v1/package.json \
  third_party/inf512-v1/src/format.js \
  third_party/inf512-v1/src/format.ts \
  third_party/inf512-v1/src/index.ts \
  third_party/inf512-v1/src/node.js \
  third_party/inf512-v1/src/node.ts \
  scripts/inf512-backup.mjs | gzip -n > "$T/payload.tgz"
NEW=$(base64 -w0 "$T/payload.tgz")

START='# INF512_PAYLOAD_START'
END='# INF512_PAYLOAD_END'
f=scripts/setup.sh
if ! grep -q "^$START\$" "$f" || ! grep -q "^$END\$" "$f"; then
  echo "markers missing in $f" >&2
  exit 1
fi

OLD=$(sed -n "/^$START\$/,/^$END\$/p" "$f")
GEN="$START
INF512_TGZ_B64=$NEW
$END"
if [ "${1:-}" = "--check" ]; then
  if [ "$OLD" = "$GEN" ]; then echo "payload up to date"; exit 0; fi
  echo "embedded payload is stale; run scripts/make-payload.sh" >&2
  exit 1
fi
awk -v s="$START" -v e="$END" -v g="$GEN" '
  $0 == s { print g; skip = 1; next }
  $0 == e { skip = 0 }
  !skip { print }' "$f" > "$T/setup.sh.new"
mv "$T/setup.sh.new" "$f"
echo "payload updated in $f (${#NEW} chars)"
