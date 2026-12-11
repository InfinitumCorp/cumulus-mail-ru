# Upstream

`third_party/inf512-v1/` vendors **InfinitumCorp/infinitum-crypto**, branch `feat/inf512-v1`,
commit `6d7b7751354059ee594cf3635e9cdf07780da371`.

Files `src/format.ts`, `src/node.ts`, `src/web.ts`, `src/index.ts`, `vectors/inf512-v1.json`,
`README.md`, `SECURITY-ENCRYPTION.md` are byte-identical to that commit's git blobs (LF, checked
out via `git cat-file -p`, so no autocrlf rewriting). Envelope bytes are frozen; do not edit here.

The extra source files, `src/format.js` and `src/node.js`, are **not** upstream: one-line re-export
shims (`export * from "./format.ts";`) that let stock Node >= 22.6 run the vendored TypeScript directly
via `node --experimental-strip-types`, which resolves only real file names (`format.js` -> `format.ts`)
without a build step. Update or regenerate them if upstream ever changes its intra-package imports.

`package.json` (type: module) and `tsconfig.json` are host-side scaffolding, not upstream code:
they mirror upstream's own package shape so `tsc -p .` (typescript 5.9 + @types/node 24 + @types/web)
typechecks the vendored sources unmodified. CI runs exactly that in `.github/workflows/check.yml`.
