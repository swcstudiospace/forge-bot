# W1 Receipt — Phase 0 local replica spike and fresh-install drill

Date: 2026-12-24 (Australia/Sydney). Host: Texas (baremetal-jxyc).
Repo: Forge, branch `feat/forge-icp-attestation-spike`, dir `attestation/`.
Realm gate: muse-ssh binding PROVEN for `/home/administrator/src/repos/Forge`
before coding (provisioner receipt Forge-binding-receipt-2026-12-24; the
provisioner ran `realm up` because the sandbox was `unbound` — self-report).

## Toolchain

- `icp --version` → `icp 1.11.0` (installed ~/bin, sha256 verified against the
  release checksum: ff5cbb5c…6000). Exit 0.
- `cargo 1.100.1`, `rustc 1.100.1`, target wasm32-unknown-unknown present.

## Builds and tests (commands + exit codes)

- `cargo test -p forge-attestation-canister` → **3 passed, 0 failed**,
  TEST_EXIT=0. (chain_is_deterministic, chain_detects_field_tamper,
  chain_detects_order_tamper.)
- `bash build-canister.sh` → WASM_EXIT=0; `forge-attestation.wasm` 907,735 bytes.
- `cargo build --release -p forge-attestation-outbox` → OUTBOX_EXIT=0.

## Local replica + canister

- `icp network start local` → PocketIC instance, gateway
  http://127.0.0.1:8000/, "Network ready". Exit 0.
- `icp canister create forge-attestation -e local` →
  `4caro-hl777-77775-aaaba-cai`. Exit 0.
- `icp canister install forge-attestation -e local --wasm ./forge-attestation.wasm`
  → installed successfully. Exit 0.
- `icp canister call forge-attestation count "()"` → `(0 : nat64)` pre-drill.

## Verification drill (three sample verdicts)

Forge test principal (spike identity, key in `attestation/identity/`, gitignored):
`7nnh4-i2ofs-jmnjh-mutdi-ualnq-ig6ki-7h7w3-cpnt7-dweze-ubzph-7q`

Fixtures (drill/): #246 re-issue (2/5, changes-requested, head
14b3c15fc9e252b8214cb8c3e0dfa8807ce0d899), #245 re-issue (5/5, pass, head
be540fa556401f70d274904bb1c4cb1fdae1b44b), #3 synthetic drill fixture (4/5).

- submit ×3 → `queued seq=0..2 (local outbox only)`; pending=3. No network touched.
- flush → `seq=0 acked log_index=0`, `seq=1 acked log_index=1`,
  `seq=2 acked log_index=2`, delivered=3 failed=0, FLUSH_EXIT=0; pending=0.
- verify index 0 → readback matches; `verify_attestation (certified update
  call): true`, VERIFY0_EXIT=0. Entry hash
  6b0da9ff5f15a9129295767f31a46dc9ab495a4476e56a10125853c26f427dad.
- verify index 1 → true, VERIFY1_EXIT=0. Entry hash
  9d5342f57b0801e976027d133873627a2edae5eb294055a8d2e85850b4e697a2.
- verify index 2 → true, VERIFY2_EXIT=0. Entry hash
  8450de52d46793fbaf979f863e3a40c0cde3847cfc216a2ccb4c290e4fd795c6.
- Tamper check: verify index 0 with an all-zero findings hash →
  `verify_attestation: false`, exit 1 (expected).
- Post-drill: `count` → `(3 : nat64)`; `log_root` →
  `8450de52d46793fbaf979f863e3a40c0cde3847cfc216a2ccb4c290e4fd795c6`
  (= entry hash of index 2 — chain root is the tip, as designed).

## W1 exit proof

Canister answers on the local replica ✓ · drill on three verdicts receipted ✓ ·
cargo tests green ✓. Full drill transcript: drill.log in the programme stage
dir on the Muse VM (~/workspace/programmes/forge-icp-attestation-nexus/stage/).

Replica lifecycle note: the PocketIC network runs detached on Texas; stop with
`icp network stop local` from attestation/. State (canister + entries) lives in
the project's `.icp` directory and persists across the wave boundary.

## Rebuild and fresh-install drill (2026-12-24)

The automated review rounds grew the canister and outbox into code that no longer compiled. Both
were rebuilt from this spike, keeping the real fixes: explicit controllers at init, a fail-closed
reviewer allowlist, reviewer-only attestation and idempotent resubmission. The fresh-install drill
of the rebuilt code is in `attestation/drill/findings-fresh-install.md`; the entry hashes above are
the original spike's.
