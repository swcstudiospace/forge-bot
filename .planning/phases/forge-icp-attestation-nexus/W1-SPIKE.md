# W1 — Phase 0 local replica spike

Programme: Forge × ICP — Verdict Attestation + Cognitive Nexus.
Spec: `~/workspace/forge-icp-design/DESIGN-NOTE.md` (Muse VM), decisions D1–D5.

Realm gate: muse-ssh binding PROVEN for this workspace 2026-12-24 (receipt in
the sota-realm-bound evidence set, Forge-binding-receipt-2026-12-24). The
provisioner ran `realm up` because the sandbox was `unbound` (self-report,
SPE-48130 rule).

Exit proof required: canister answers on a local replica on Texas, verification
drill on three sample verdicts receipted, cargo tests green.

**Status at reviewed HEAD: NOT MET (F-14/F-48).** The receipted drill ran
against pre-fix code; a fresh-install re-drill at HEAD (install ->
`set_reviewer_allowed` -> submit -> flush -> verify) has not been
executed or receipted, including in the round-5 review-fix session
(no replica run). Round-6 (F-50): still not executed or receipted
in the round-6 review-fix session (no replica run available there).
Round-8 (F-14): still not executed or receipted at reviewed HEAD
`861656bb207902554b9b1da108d9dafe93c28d6b` (no replica/network run
in that session); W1 exit is not claimed by this spike.
Do not cite this spike as W1-complete, and do not
merge as Phase-0/W1 proof until that re-drill is executed and receipted.
Round-10 (F-42): still not executed or receipted at reviewed HEAD
`684c0b0bfcfe28c896653c67acd09be223778fe8` (no replica run in that
session); W1 exit is not claimed by this spike.
Round-13 (F-64): still not executed or receipted at reviewed HEAD
`a6161ad975340f5aa52d849f6dc4278c2e655b9e`; W1 exit is not claimed by
this spike and merge as Phase-0/W1 proof remains blocked until the
fresh-install re-drill is executed and receipted.
F-72: still not executed or receipted at reviewed HEAD
`beaf7fe776c27aaa10664356990c86440cbdfeea` (no replica run in this
review-fix session; shell execution disabled). The only drill in
`W1-RECEIPT.md` remains the historical pre-fix transcript, predating
the explicit `(vec principal)` init and fail-closed allowlist; do not
merge as Phase-0/W1 proof until the fresh-install re-drill (install ->
`set_reviewer_allowed` -> submit -> flush -> verify on a fresh
replica) is run and receipted there.

Components live under `attestation/` in this repo (branch
`feat/forge-icp-attestation-spike`): canister crate, outbox client, candid
interface, build script. Toolchain: icp-cli 1.11.0 (checksum-verified install
in `~/bin` on Texas), Rust 1.100.1, wasm32-unknown-unknown.
