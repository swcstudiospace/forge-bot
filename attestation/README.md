# Forge × ICP — Attestation (Component A)

Verdict attestation for Forge (Duet), per `forge-icp-design/DESIGN-NOTE.md`
(Muse VM: `~/workspace/forge-icp-design/DESIGN-NOTE.md`). Owner decisions
D1–D5 (2026-12-24) are recorded in that note.

- `canister/` — Rust CDK canister: append-only, hash-chained attestation log
  in stable structures; chain root published as certified data per write;
  `verify_attestation` is an update call (consensus-certified answer).
  Depends on **zero Anda code**, by design.
- `outbox/` — runner-side client. `submit` queues a verdict locally and
  returns without touching the network (fire-and-forget); `flush` delivers
  pending entries and never fails the caller on a chain outage; `verify`
  performs the read-back + certified verification drill.
- `forge-attestation.did` — the canister's candid interface.

Phase 0 (W1) runs entirely on a local ICP replica. Mainnet is W3, gated on
Ove's cycles funding act (D1) with Ove as sole controller (D3), in shadow
(witness) mode (D4).
