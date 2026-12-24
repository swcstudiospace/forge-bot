# F-30 — Fresh-install re-drill: NOT EXECUTED at reviewed HEAD

Status at HEAD 40621cbdeb036175f1a8a3fe0617e3f68145687a: **not run on a real
replica; no receipt exists**. This note receipts the gap only — it is not
proof. Do not merge as W1/Phase-0 proof until the drill below is executed
and its verdict JSON is committed alongside this file.

Required drill (explicit init argument, fail-closed bootstrap):

1. Install the canister with an explicit `(vec principal)` init argument
   (empty vec must fail install; anonymous/management principal must fail).
2. Confirm `attest` traps before any reviewer is listed (empty allowlist
   admits nobody, including the installer).
3. Call `set_reviewer_allowed` from a listed controller for the reviewer.
4. `submit`/`attest` one verdict via the outbox identity; capture log index.
5. `flush` (no-op redelivery / dedup ack), then `verify` against the
   consensus-certified `verify_attestation` result.

Record: replica URL/canister id, init argument, each call's result, and the
verify verdict. Host unit tests do not substitute for this drill.
