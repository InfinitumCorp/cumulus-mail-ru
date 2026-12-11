#!/bin/bash
# Regenerate the INF512 payload embedded in scripts/setup.sh: a tarball
# containing the vendored inf512-v1 runtime (byte-identical sources) plus the
# backup seal/open helper. setup.sh unpacks it to /opt/cumulus-mail/inf512.
#
#   scripts/make-payload.sh          rewrite the payload line in scripts/setup.sh
#   scripts/make-payload.sh --check  exit 0 iff the embedded payload holds the
#                                    same files+contents as regenerating now
#                                    (CI drift guard)
#
# Run from anywhere. Updates the line between INF512_PAYLOAD_START/END markers.
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PAYLOAD_FILES=(
  third_party/inf512-v1/package.json
  third_party/inf512-v1/src/format.js
  third_party/inf512-v1/src/format.ts
  third_party/inf512-v1/src/index.ts
  third_party/inf512-v1/src/node.js
  third_party/inf512-v1/src/node.ts
  scripts/inf512-backup.mjs
)
build() { tar -czf "$1" "${PAYLOAD_FILES[@]}"; }
START='# INF512_PAYLOAD_START'
END='# INF512_PAYLOAD_END'
f=scripts/setup.sh
if ! grep -q "^$START\$" "$f" || ! grep -q "^$END\$" "$f"; then
  echo "markers missing in $f" >&2
  exit 1
fi
# Extract just the embedded base64 (strips marker lines, keeps any comment rows out).
extract_embedded_b64() {
  awk -v s="$START" -v e="$END" '$0 == s { on = 1; next } $0 == e { on = 0 }
    on && /^INF512_TGZ_B64=/ { sub(/^INF512_TGZ_B64=/, ""); printf "%s", $0 }' "$f"
}

if [ "${1:-}" = "--check" ]; then
  # Compare CONTENT, not bytes: tar metadata (mtimes, uids) legitimately varies
  # per generating platform while every shipped file stays identical.
  mkdir -p "$T/emb" "$T/gen"
  extract_embedded_b64 > "$T/emb.b64"
  [ -s "$T/emb.b64" ] || { echo "embedded payload missing from $f" >&2; exit 1; }
  base64 -d "$T/emb.b64" | tar -xzf - -C "$T/emb"
  build "$T/gen.tgz"
  tar -xzf "$T/gen.tgz" -C "$T/gen"
  if diff -r "$T/emb" "$T/gen" > "$T/diff.txt"; then
    echo "payload up to date (${#PAYLOAD_FILES[@]} files)"
    exit 0
  fi
  cat "$T/diff.txt" >&2
  echo "embedded payload is stale; run scripts/make-payload.sh" >&2
  exit 1
fi

build "$T/payload.tgz"
NEW=$(base64 -w0 "$T/payload.tgz")
GEN="$START
INF512_TGZ_B64=$NEW
$END"
awk -v s="$START" -v e="$END" -v g="$GEN" '
  $0 == s { print g; skip = 1; next }
  $0 == e { skip = 0 }
  !skip { print }' "$f" > "$T/setup.sh.new"
mv "$T/setup.sh.new" "$f"
echo "payload updated in $f (${#NEW} chars)"
