#!/bin/bash
# Run from the PC: sends site.env + setup.sh to the server over SSH and runs it there. Retries, because
# SSH into Russia drops at times. The server downloads the pinned infinitum-nexus commit itself.
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1
# shellcheck disable=SC1091
. ./site.env
for i in 1 2 3 4 5; do
  if { cat site.env; cat scripts/setup.sh; } | ssh -o ConnectTimeout=40 -o ServerAliveInterval=15 "$SSH_HOST" 'bash -s'; then exit 0; fi
  echo "[deploy] attempt $i failed; retrying" >&2; sleep 10
done
exit 1
