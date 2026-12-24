# F-30 — Fresh-install re-drill: NOT EXECUTED at reviewed HEAD

Status at reviewed HEAD 9907695062540f0cbc4579de87f580abd82d1522 (F-57):
**not run on a real replica; no receipt exists**. This note receipts the
gap only — it is not proof. Do not merge as W1/Phase-0 proof until the
drill below is executed and its verdict JSON is committed alongside this
file. Host unit tests and the historical pre-fix transcript do not prove
this bootstrap path.

Required drill (explicit init argument, fail-closed bootstrap):

1. Install the canister with an explicit `(vec principal)` init argument
   (empty vec must fail install; anonymous/management principal must
   fail). Also record init candid-decode failures on the real replica:
   a no-argument install and a wrong-type argument must trap on decode.
2. Before any `set_reviewer_allowed`, confirm fail-closed empty
   allowlist: `attest` is rejected for every caller, including the
   installer/controller (empty allowlist admits nobody).
3. Call `set_reviewer_allowed` from a listed controller for the reviewer.
4. `submit`/`attest` one verdict via the outbox identity; capture log index.
5. `flush` (no-op redelivery / dedup ack), then `verify` against the
   consensus-certified `verify_attestation` result.

Record: replica URL/canister id, init argument, each call's result, and the
verify verdict. Host unit tests do not substitute for this drill.
