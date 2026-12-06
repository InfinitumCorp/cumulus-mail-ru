// Test harness for inf512-v1 in cumulus-mail-ru. Runs on stock Node >= 22.6,
// zero dependencies. Exits 0 only if every case passes.
//
//   node scripts/inf512-test.mjs
//
// Covers (per the inf512 work definition):
//   - known-answer vectors from third_party/inf512-v1/vectors/inf512-v1.json
//     (sha512, hmacSha512, hkdfSha512, gcm, xtsRaw, xtsEnvelope, argon2idMaster,
//      equal-halves rejection);
//   - round-trip through the real call path: scripts/inf512-backup.mjs run as a
//     subprocess exactly like setup.sh's backup job runs it;
//   - tamper (one flipped ciphertext byte must fail), wrong key, wrong info;
//   - migration of pre-existing plaintext (migrateToGcm), INF5 passthrough;
//   - parity between implementations where two exist: node.ts vs web.ts GCM
//     envelopes byte-identical for fixed salt/nonce;
//   - key-file decoding used by setup.sh-written master files (hex and base64).
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const VENDOR = path.join(root, "third_party", "inf512-v1");
const HELPER = path.join(root, "scripts", "inf512-backup.mjs");
// expected-failure subprocess runs must not spew their (correct) errors into the log
const STDIO_QUIET = { stdio: ["ignore", "ignore", "ignore"] };

const pathUrl = (p) => "file:///" + p.replace(/\\/g, "/").replace(/^\/+/, "");
const { sealGcm, openGcm, sealXts, openXts, xtsRaw, hkdfSha512, sha512, hmacSha512,
  argon2idMaster, randomMaster, tweakFromSector, migrateToGcm } = await import(
    pathUrl(path.join(VENDOR, "src", "node.ts")));
const W = await import(pathUrl(path.join(VENDOR, "src", "web.ts")));

const hx = (h) => (h ? Uint8Array.from(h.match(/../g).map((x) => parseInt(x, 16))) : new Uint8Array(0));
const tx = (u) => Buffer.from(u).toString("hex");
let pass = 0, fail = 0;
const ok = (name) => { pass++; console.log(`ok   ${name}`); };
const bad = (name, e) => { fail++; console.log(`FAIL ${name}: ${e?.message ?? e}`); };
function check(name, fn) {
  try { fn(); ok(name); } catch (e) { bad(name, e); }
}
async function checkAsync(name, fn) {
  try { await fn(); ok(name); } catch (e) { bad(name, e); }
}

// ---------------------------------------------------------------- vectors
const V = JSON.parse(fs.readFileSync(path.join(VENDOR, "vectors", "inf512-v1.json"), "utf8"));

check("KAT sha512", () => {
  for (const v of V.sha512) if (tx(sha512(hx(v.input))) !== v.digest) throw new Error("digest mismatch");
});
check("KAT hmacSha512", () => {
  for (const v of V.hmacSha512) if (tx(hmacSha512(hx(v.key), hx(v.data))) !== v.mac) throw new Error("mac mismatch");
});
check("KAT hkdfSha512", () => {
  for (const v of V.hkdfSha512)
    if (tx(hkdfSha512(hx(v.master), hx(v.salt), v.info, v.length)) !== v.okm) throw new Error("okm mismatch");
});
check("KAT gcm seal/open through node.ts", () => {
  for (const g of V.gcm) {
    const m = hx(g.master), pt = hx(g.plaintext);
    const env = sealGcm(m, g.info, pt, { salt: hx(g.salt), nonce: hx(g.nonce) });
    if (tx(env) !== g.envelope) throw new Error("envelope mismatch");
    if (tx(openGcm(m, g.info, env)) !== tx(pt)) throw new Error("round-trip mismatch");
  }
});
check("KAT xtsRaw", () => {
  for (const v of V.xtsRaw) if (tx(xtsRaw(hx(v.key), hx(v.tweak), hx(v.plaintext), true)) !== v.ciphertext)
    throw new Error("xts ciphertext mismatch");
});
check("KAT xtsEnvelope seal/open", () => {
  for (const x of V.xtsEnvelope) {
    const m = hx(x.master), pt = hx(x.plaintext);
    const env = sealXts(m, x.info, pt, hx(x.tweak), { salt: hx(x.salt) });
    if (tx(env) !== x.envelope) throw new Error("envelope mismatch");
    if (tx(openXts(m, x.info, env)) !== tx(pt)) throw new Error("round-trip mismatch");
  }
});
check("KAT argon2idMaster", () => {
  for (const v of V.argon2idMaster)
    if (tx(argon2idMaster(hx(v.password), hx(v.salt), v.info,
      { memory: v.memoryKiB, passes: v.passes, parallelism: v.parallelism })) !== v.master)
      throw new Error("argon2id mismatch");
});
check("negative: equal XTS halves rejected", () => {
  const k = hx(V.negative.xtsEqualHalvesKey);
  let threw = false;
  try { xtsRaw(k, tweakFromSector(0n), new Uint8Array(32), true); } catch { threw = true; }
  if (!threw) throw new Error("equal halves accepted");
});

// ------------------------------------------------- helper subprocess (real path)
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "inf512-mailru-test-"));
try {
  const ptFile = path.join(tmp, "plain.tgz");
  fs.writeFileSync(ptFile, Buffer.concat([Buffer.from("cumulus-mail test payload\n"), Buffer.alloc(4096, 7)]));
  const keyHex = path.join(tmp, "master.hex");
  fs.writeFileSync(keyHex, tx(randomMaster()));
  const keyB64 = path.join(tmp, "master.b64");
  fs.writeFileSync(keyB64, Buffer.from(randomMaster()).toString("base64") + "\n");

  const enc = path.join(tmp, "enc.bin");
  execFileSync(process.execPath, [HELPER, "seal", ptFile, enc, keyHex]);
  check("helper envelope carries INF5 header", () => {
    if (fs.readFileSync(enc).subarray(0, 4).toString() !== "INF5") throw new Error("no magic");
  });
  const dec = path.join(tmp, "dec.tgz");
  execFileSync(process.execPath, [HELPER, "open", enc, dec, keyHex]);
  check("helper round-trip through subprocess", () => {
    if (!fs.readFileSync(dec).equals(fs.readFileSync(ptFile))) throw new Error("payload differs");
  });
  check("helper fresh salt per seal (envelopes differ)", () => {
    const enc2 = path.join(tmp, "enc2.bin");
    execFileSync(process.execPath, [HELPER, "seal", ptFile, enc2, keyHex]);
    if (fs.readFileSync(enc2).equals(fs.readFileSync(enc))) throw new Error("reused salt/nonce");
  });
  const tampered = path.join(tmp, "tampered.bin");
  fs.copyFileSync(enc, tampered);
  { const b = fs.readFileSync(tampered); b[60] ^= 0xff; fs.writeFileSync(tampered, b); }
  check("tamper: one flipped byte must fail", () => {
    let out = null;
    try { out = path.join(tmp, "t.out"); execFileSync(process.execPath, [HELPER, "open", tampered, out, keyHex], STDIO_QUIET); }
    catch { return; }
    throw new Error("tampered envelope opened cleanly into " + out);
  });
  check("wrong key must fail", () => {
    const k2 = path.join(tmp, "master2.hex");
    fs.writeFileSync(k2, tx(randomMaster()));
    try { execFileSync(process.execPath, [HELPER, "open", enc, path.join(tmp, "w.out"), k2], STDIO_QUIET); }
    catch { return; }
    throw new Error("wrong key opened the envelope");
  });
  check("wrong info string must fail", () => {
    try { execFileSync(process.execPath, [HELPER, "open", enc, path.join(tmp, "i.out"), keyHex,
      "cumulus-mail|backup|someother"], STDIO_QUIET); }
    catch { return; }
    throw new Error("wrong info opened the envelope");
  });
  check("base64 master key file works end to end", () => {
    const encB = path.join(tmp, "enc-b64.bin");
    execFileSync(process.execPath, [HELPER, "seal", ptFile, encB, keyB64]);
    const decB = path.join(tmp, "dec-b64.tgz");
    execFileSync(process.execPath, [HELPER, "open", encB, decB, keyB64]);
    if (!fs.readFileSync(decB).equals(fs.readFileSync(ptFile))) throw new Error("payload differs");
  });
  check("short/missing master key fails loudly (nonzero exit)", () => {
    const shortF = path.join(tmp, "short.hex");
    fs.writeFileSync(shortF, "aabbcc");
    for (const kf of [shortF, path.join(tmp, "missing")]) {
      try { execFileSync(process.execPath, [HELPER, "seal", ptFile, path.join(tmp, "s.out"), kf], STDIO_QUIET); }
      catch { continue; }
      throw new Error(`key file ${kf} was accepted`);
    }
  });

  // ---------------------------------------------------- migration semantics
  check("migration: plaintext -> GCM envelope; INF5 passthrough", () => {
    const m = randomMaster();
    const legacy = new TextEncoder().encode("pre-inf512 mailbox data");
    const migrated = migrateToGcm(m, "inf512-v1|cumulus-mail|backup|mig-1", legacy);
    if (tx(openGcm(m, "inf512-v1|cumulus-mail|backup|mig-1", migrated)) !== tx(legacy))
      throw new Error("migrated envelope does not open to original");
    const again = migrateToGcm(m, "whatever", migrated);
    if (tx(again) !== tx(migrated)) throw new Error("INF5 data was re-sealed instead of passed through");
  });

  // --------------------------------------------- node.ts / web.ts parity
  await checkAsync("parity: node.ts vs web.ts GCM envelopes", async () => {
    for (const g of V.gcm) {
      const m = hx(g.master), pt = hx(g.plaintext), o = { salt: hx(g.salt), nonce: hx(g.nonce) };
      const nEnv = tx(sealGcm(m, g.info, pt, o));
      const wEnv = tx(await W.sealGcm(m, g.info, pt, o));
      if (nEnv !== wEnv || nEnv !== g.envelope) throw new Error("implementations disagree");
      if (tx(await W.openGcm(m, g.info, await W.sealGcm(m, g.info, pt))) !== tx(pt))
        throw new Error("web.ts round-trip broken");
    }
  });
} finally {
  fs.rmSync(tmp, { recursive: true, force: true });
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
