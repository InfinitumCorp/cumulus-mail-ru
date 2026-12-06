// inf512-v1 at-rest encryption for Cumulus://Mail (Russia) backups.
//
// Seals the nightly /var/lib/cumulus-mail data tarball with the vendored
// inf512-v1 Node reference (third_party/inf512-v1, byte-identical to
// InfinitumCorp/infinitum-crypto@6d7b775): AES-256-GCM under a 512-bit master
// key, fresh 32-byte salt + 12-byte nonce per envelope, frozen INF5 wire format.
//
//   node inf512-backup.mjs seal <in> <out> <masterFile> [info]
//   node inf512-backup.mjs open <in> <out> <masterFile> [info]
//
// Master key file: exactly 64 bytes of key material as hex (128 chars) or
// base64 (~86 chars), whitespace/newline tolerated — written by setup.sh from
// INF512_MASTER_KEY. The info string binds the backup id into the HKDF
// derivation; default: cumulus-mail|backup|nightly.
//
// Without a master key nothing here runs: setup.sh falls back to an unencrypted
// tarball and logs one loud warning (no-key = no behaviour change, per the
// inf512 work definition). Tampered or wrong-key envelopes fail loudly here:
// GCM authentication rejects them before any plaintext is written.
import * as fs from "node:fs";
import { sealGcm, openGcm } from "../third_party/inf512-v1/src/node.js";

const usage = "usage: node inf512-backup.mjs seal|open <in> <out> <masterFile> [info]";

export function decodeKey(raw) {
  const s = String(raw).trim();
  let buf;
  if (/^[0-9a-fA-F]{128}$/.test(s)) {
    buf = Buffer.from(s, "hex");
  } else if (/^[0-9a-zA-Z+/=\s]+$/.test(s) && s.replace(/\s+/g, "").length >= 86) {
    buf = Buffer.from(s.replace(/\s+/g, ""), "base64");
  }
  if (!buf || buf.length !== 64) {
    const got = buf ? buf.length : 0;
    throw new Error(`master key must be 64 bytes (128 hex or ~86 base64 chars); decoded ${got}`);
  }
  return new Uint8Array(buf);
}

function readMaster(file) {
  let raw;
  try {
    raw = fs.readFileSync(file, "utf8");
  } catch (e) {
    throw new Error(`cannot read master key file ${file}: ${e.message}`);
  }
  try {
    return decodeKey(raw);
  } catch (e) {
    throw new Error(`bad master key in ${file}: ${e.message}`);
  }
}

const [, , mode, inFile, outFile, masterFile, info = "cumulus-mail|backup|nightly"] = process.argv;
if ((mode !== "seal" && mode !== "open") || !inFile || !outFile || !masterFile) {
  console.error(usage);
  process.exit(2);
}
let data;
try {
  data = fs.readFileSync(inFile);
} catch (e) {
  console.error(`INF512: cannot read input ${inFile}: ${e.message}`);
  process.exit(1);
}
const master = readMaster(masterFile);
try {
  const out = mode === "seal"
    ? sealGcm(master, info, new Uint8Array(data))
    : openGcm(master, info, new Uint8Array(data));
  fs.writeFileSync(outFile, Buffer.from(out));
} catch (e) {
  console.error(`INF512: ${mode} failed: ${e.message}`);
  process.exit(1);
}
