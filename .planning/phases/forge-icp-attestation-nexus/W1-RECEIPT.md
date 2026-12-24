# W1 Receipt — Phase 0 local replica spike

> **STATUS: NOT W1-COMPLETE (F-10, round-2).** This receipt records a
> drill run against pre-fix code. A fresh-install re-drill at reviewed
> HEAD (install -> `set_reviewer_allowed` -> submit -> flush -> verify)
> was **not executed**, and W1 exit proof is **NOT receipted** below.
> Do not merge or cite this PR as proving W1 exit; re-receipt at HEAD
> is required first. See "W1 exit proof" at the end of this file.
>
> **MERGE BLOCKED (F-36):** do not merge this PR as W1/Phase-0 proof.
> **MERGE GATE (F-14):** merging before a fresh-install re-drill at
> reviewed HEAD (install -> `set_reviewer_allowed` -> submit -> flush
> -> verify, on a fresh local replica) leaves the bootstrap /
> allowlist / init path unproven at HEAD. The drill transcript below
> is historical pre-fix evidence only and must not be cited as proof
> for this PR.
>
> **Round-5 (F-48):** the fresh-install re-drill at reviewed HEAD was
> still not executed or receipted in the round-5 review-fix session
> (no replica run); this file therefore still does NOT receipt W1
> exit, and merging as Phase-0/W1 proof remains blocked until that
> re-drill is executed and receipted here.
>
> **Round-6 (F-50):** still NOT executed or receipted in the round-6
> review-fix session (no replica run available there); W1 exit proof
> remains **NOT receipted** and this PR remains merge-blocked as
> Phase-0/W1 proof until the fresh-install re-drill at reviewed HEAD
> is executed and receipted here.
>
> **Round-7 (F-6):** still NOT executed or receipted at reviewed HEAD
> `edfee9b8550f9aa7cc3268fbb90fc3021d1946c1` in the round-7 review-fix
> session (no replica run available there). The drill transcript below
> predates the allowlist gate and init-caller seeding, so install ->
> `set_reviewer_allowed` -> submit -> flush -> verify — including init
> caller derivation and fail-closed bootstrap on a real replica —
> remains unproven at HEAD. Do not merge as W1/Phase-0 proof until that
> fresh-install re-drill is run and receipted here.
>
> **Round-10 (F-42):** still NOT executed or receipted at reviewed HEAD
> `684c0b0bfcfe28c896653c67acd09be223778fe8` in the round-10
> review-fix session (no replica run available there). W1 exit
> remains NOT receipted and merge remains blocked as Phase-0/W1
> proof until install -> `set_reviewer_allowed` -> submit -> flush ->
> verify is run on a fresh local replica at HEAD and receipted here;
> the historical pre-fix transcript below is not that proof.
>
> **Round-12 (F-26):** still NOT executed or receipted at reviewed HEAD
> `b4317ea83a04ba81c7eb4d713e772a0569b92f10` in this review-fix
> session (no replica/network run available there; shell execution
> disabled). The init `(vec principal)` -> `set_reviewer_allowed` ->
> submit -> flush -> verify bootstrap, including candid install
> argument handling and fail-closed allowlist on a real replica,
> remains unproven at HEAD; host unit tests and the historical
> pre-fix drill transcript do not prove it. W1 exit remains NOT
> receipted and merge remains blocked as Phase-0/W1 proof until that
> fresh-install re-drill is executed and receipted here.
>
> **Round-3 (F-57):** still NOT executed or receipted at reviewed HEAD
> `9907695062540f0cbc4579de87f580abd82d1522` in this review-fix session
> (no replica/network run available; shell execution disabled). Install
> with explicit `(vec principal)` (incl. init candid-decode failures)
> -> fail-closed empty allowlist -> `set_reviewer_allowed` -> submit ->
> flush -> verify on a real replica remains unproven; host unit tests
> and the historical pre-fix transcript do not prove the bootstrap path
> this PR introduces. W1 exit remains NOT receipted and merge remains
> blocked as Phase-0/W1 proof until that drill is executed and
> receipted here. See `attestation/drill/findings-fresh-install.md`.
>
> **Round-13 (F-64):** still NOT executed or receipted at reviewed HEAD
> `a6161ad975340f5aa52d849f6dc4278c2e655b9e`. Explicit `(vec principal)`
> init/candid decode, empty/anonymous/management controller rejection,
> fail-closed allowlist, `set_reviewer_allowed`, submit/flush/verify on
> a real replica remain unproven; host tests plus the historical
> pre-fix transcript do not prove that path. Do not merge as
> W1/Phase-0 proof until that drill is run and receipted here.
>
> **F-72:** still NOT executed or receipted at reviewed HEAD
> `beaf7fe776c27aaa10664356990c86440cbdfeea` in this review-fix session
> (no replica run available; shell execution disabled). The only drill
> receipted here remains the historical pre-fix transcript, predating
> the explicit `(vec principal)` init and fail-closed allowlist. Do
> not merge as Phase-0/W1 proof until the fresh-install re-drill
> (install -> `set_reviewer_allowed` -> submit -> flush -> verify on a
> fresh replica) is run and receipted here.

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
  TEST_EXIT=0 at drill time. (chain_is_deterministic, chain_detects_field_tamper,
  chain_detects_order_tamper.) Errata (F-92/F-11): the suite has since
  grown well beyond the drill-time count — the "3" above is the
  historical count, not a current one; re-run the command on a fresh
  checkout for the current count and result.
- `bash build-canister.sh` → WASM_EXIT=0; `forge-attestation.wasm` 907,735 bytes.
- `cargo build --locked --release -p forge-attestation-outbox` → OUTBOX_EXIT=0.

## Local replica + canister

- `icp network start local` → PocketIC instance, gateway
  http://127.0.0.1:8000/, "Network ready". Exit 0.
- `icp canister create forge-attestation -e local` →
  `4caro-hl777-77775-aaaba-cai`. Exit 0.
- `icp canister install forge-attestation -e local --wasm ./forge-attestation.wasm`
  → installed successfully. Exit 0.
- `icp canister call forge-attestation count "()"` → `(0 : nat64)` pre-drill.

## Verification drill (three sample verdicts) — HISTORICAL pre-fix transcript only

> F-50: everything in this section (hashes, counts, install without
> `--argument`, no allowlist) predates the explicit `(vec principal)`
> init argument and the fail-closed allowlist at HEAD. It is retained
> as a historical record only and is NOT evidence for the code in
> this PR; presenting its hashes/counts as current proof would be
> wrong. The fresh-install re-drill at HEAD remains NOT executed
> (see the status banner at the top) and merge as Phase-0/W1 proof
> remains blocked until it is run and receipted here.

Forge test principal (spike identity, key in `attestation/identity/`, gitignored):
`7nnh4-i2ofs-jmnjh-mutdi-ualnq-ig6ki-7h7w3-cpnt7-dweze-ubzph-7q`

Fixtures (drill/): #246 re-issue (2/5, changes-requested, head
14b3c15fc9e252b8214cb8c3e0dfa8807ce0d899), #245 re-issue (5/5, pass, head
be540fa556401f70d274904bb1c4cb1fdae1b44b), #3 synthetic drill fixture (4/5).

- Allowlist bootstrap (required at HEAD, fail-closed — added after the
  drill): a canister controller must first call
  `set_reviewer_allowed("7nnh4-i2ofs-jmnjh-mutdi-ualnq-ig6ki-7h7w3-cpnt7-dweze-ubzph-7q", true)`;
  on an empty allowlist every `attest` traps "reviewer is not on the
  allowlist". The drill below succeeded because the gate did not yet
  exist; on a fresh canister, run this step before the first flush.
- F-24 errata (supersedes the install/bootstrap note above): at the
  reviewed HEAD, `init` required an explicit `(vec principal)` of
  app-level controllers and the install command above passes no
  `--argument`, so a fresh install either trapped on argument decode or
  left the app-level controller list empty and bricked the canister —
  no caller could then ever call `set_reviewer_allowed`. That list is
  NOT the IC platform controller list from canister creation. Corrected
  flow at HEAD (F-25 errata): `init` takes an explicit `(vec principal)`
  of app-level controllers, so the corrected sequence is
  `icp canister install forge-attestation -e local --wasm ./forge-attestation.wasm --argument '(vec principal "<controller-principal>")'`,
  then that controller calls `set_reviewer_allowed`
  for the reviewer principal, then flush. A fresh-install re-drill on a
  local replica at this HEAD is still required to re-receipt it; it was
  not re-executed in the fixing session.
Round-8 (F-14): still NOT executed or receipted at reviewed HEAD
`861656bb207902554b9b1da108d9dafe93c28d6b` in the round-8
review-fix session (no replica/network run available there). W1
exit remains NOT receipted and this PR remains merge-blocked as
Phase-0/W1 proof until install -> `set_reviewer_allowed` ->
submit -> flush -> verify is run on a fresh local replica at
HEAD and receipted here.
Round-9 (F-25/F-28): init is explicit `(vec principal)` at HEAD (errata
above corrected); the fresh-install re-drill is still NOT executed or
receipted in this session — W1 exit remains NOT receipted and merge
remains blocked as Phase-0/W1 proof.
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

**NOT receipted at this HEAD (F-51; F-72 at `beaf7fe776c27aaa10664356990c86440cbdfeea`).** The drill above ran against pre-fix
code (before the allowlist gate and the `init` change) and is stale for
the code in this PR; a fresh-install re-drill at this HEAD was not
executed, so "drill on three verdicts receipted" must not be read as a
W1 exit proof here. Re-run the corrected flow in the errata above on a
fresh local replica and re-receipt before claiming W1 exit. Historical
pre-fix drill transcript only: drill.log in the programme stage dir on
the Muse VM (~/workspace/programmes/forge-icp-attestation-nexus/stage/).

Replica lifecycle note: the PocketIC network runs detached on Texas; stop with
`icp network stop local` from attestation/. State (canister + entries) lives in
the project's `.icp` directory and persists across the wave boundary.
