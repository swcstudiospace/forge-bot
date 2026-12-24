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

Only the reviewer principal itself may attest (no controller bypass, F-35);
`verify_attestation_full(index, expected)` certifies all expected fields and
`attested_by == reviewer_principal`, while `verify_attestation_range` walks
bounded (<=100-entry) windows for long logs (F-33/F-51). Score is `0/5`..`5/5`
and verdict is `pass`/`changes-requested` only (F-37). Loopback root-key
fetch requires `--allow-local-replica` (F-40); flush stops at the first
failure to preserve seq order (F-41); corrupt outbox lines are quarantined
to `*.corrupt.*`, never bricking the queue (F-46). After a trap between
the LOG insert and the COUNT write (F-45/F-32), an orphan tip remains
visible via `get_attestation`/`find_by_pr*`; scans and verify bound by
the effective LOG tip, and `chain_snapshot().0` reports that effective tip
(may exceed `count()` for a not-yet-reconciled orphan; an orphan whose ROOT write also trapped
still fails verify closed until the next `attest`/`post_upgrade`
reconciles COUNT/ROOT). Bounded `verify_attestation*_bounded`/`verify_attestation_range`
windows prove canonical membership only when tied to consensus state
(tip ROOT or checkpoint anchor, F-31/F-39) — an explicit caller-supplied
end root alone never certifies a standalone window. F-51: non-tip
windows are exact-root self-consistency only and must be composed by
the caller as contiguous windows to a tip-tied final window (outbox
`verify_chain`/`verify_first_window` under a stable snapshot), which
verifies valid entries >200 behind the tip on a checkpoint-at-tip log;
standalone `chain_window` still fails untied windows closed.
Build with `build-canister.sh` (`--locked`; it no longer sources host env files, F-48;
it also refuses compiler/toolchain-redirection env such as `RUSTFLAGS`/`RUSTC_WRAPPER`/
`RUSTUP_TOOLCHAIN`/`CARGO_BUILD_TARGET`/per-target linker vars and `.cargo/config`
redirection, walks only repo-local path components so symlinked system prefixes
(macOS `/tmp`, `/home`, Nix/Homebrew) still build, uses an
unpredictable tmp name, and honors an optional `FORGE_ATTESTATION_WASM_SHA256` pin, F-1/F-42/F-43).
`attest` returns `result nat64 : AttestError` (F-45/F-68): `Transient` is
retryable (the outbox leaves the entry pending without burning delivery
attempts); `NotAllowlisted`/`QuotaExceeded`/`GlobalCapExceeded` are Counted
(burn one attempt per flush, quarantine at `MAX_DELIVERY_ATTEMPTS`, resettable
via outbox `reset` after relisting/fixing the reviewer);
only `InvalidInput`/`CallerMismatch` are permanent.
Build the outbox likewise with `cargo build --locked --release -p forge-attestation-outbox` (F-12).

## Deployment & bootstrap (F-24)

`init` takes an explicit `(vec principal)` argument seeding the
app-level controllers. F-18: seeding from `ic_cdk::caller()` was wrong —
at init that caller is the management canister (`aaaaa-aa`), which no
user identity can authenticate as, so a fresh install was bricked.
Empty, anonymous, or management-canister controller lists trap the
install instead of bricking it silently. Install with:

```
icp canister install forge-attestation -e local --wasm ./forge-attestation.wasm --argument '(vec principal "<controller-principal>")'
```

Fresh-install replica drill proving this bootstrap (install ->
`set_reviewer_allowed` -> submit -> flush -> verify) is still required
before W1 exit can be receipted — see the MERGE BLOCKED note below; do
not cite host unit tests as that proof.

The allowlist is fail-closed (empty admits nobody), so that controller
must bootstrap the first reviewer before any `attest`:

```
icp canister call forge-attestation set_reviewer_allowed '("<reviewer-principal>", true)'
```

A no-`--argument` install traps on candid decode (init requires the
`(vec principal)` argument), and an empty, anonymous, or
management-canister controller list traps in `derive_init_controllers`
instead of bricking silently — see the deployment block above; there is
no first-caller claim path.

App-level controllers rotate via `set_controller(principal, allowed)`
(controller-only; removing the last listed controller is refused), so a
lost/compromised deployer key does not permanently control the allowlist.
`init` seeds only the explicit `--argument` principals (never the
install caller — at init `ic_cdk::caller()` is the management canister):
restrict install rights to the intended deployer and pass that
principal explicitly, per the install command above.

> **MERGE BLOCKED — W1 exit is NOT receipted at HEAD (F-14/F-36/F-38):** the
> historical drill in `W1-RECEIPT.md` ran against pre-fix code and a
> fresh-install re-drill at reviewed HEAD was NOT executed. Do not merge
> this PR as Phase-0/W1 proof until that re-drill is executed and
> receipted; unit tests alone do not prove the bootstrap path.
> Round-4 (F-38): the re-drill (install -> set_reviewer_allowed ->
> submit -> flush -> verify) is still NOT executed or re-receipted —
> this fix session ran no replica drill, so the init-caller seeding
> and fail-closed allowlist bootstrap remain unproven on a real
> replica and this PR must not merge as Phase-0/W1 proof.
> Round-5 (F-48): still NOT executed or receipted at reviewed HEAD in
> this review-fix session (no replica run); merge remains blocked as
> Phase-0/W1 proof until a fresh-install re-drill is executed and
> receipted — do not cite host unit tests as that proof.
> Round-6 (F-50): still NOT executed or receipted at reviewed HEAD in
> the round-6 review-fix session (no replica run available there);
> merge remains blocked as Phase-0/W1 proof until that re-drill is
> executed and receipted — do not cite host unit tests as that proof.
> Round-8 (F-14): still NOT executed or receipted at reviewed HEAD
> `861656bb207902554b9b1da108d9dafe93c28d6b` in this review-fix
> session (no replica/network run available); W1 exit is NOT claimed
> here and merge remains blocked as Phase-0/W1 proof until a
> fresh-install re-drill (install -> `set_reviewer_allowed` ->
> submit -> flush -> verify) is executed and receipted in
> `W1-RECEIPT.md` — do not cite host unit tests or the historical
> pre-fix drill as that proof.
> Round-9 (F-25/F-28/F-35): init is explicit `(vec principal)` everywhere
> (this README, `icp.yaml`, `.did`, code agree); the fresh-install
> re-drill is still NOT executed or receipted in this session, so merge
> remains blocked as Phase-0/W1 proof. Dependencies are pinned by the
> committed `Cargo.lock` (`--locked` builds); no vulnerability audit
> (e.g. `cargo audit`) was run in this session — run one before mainnet.
> Round-10 (F-42): still NOT executed or receipted at reviewed HEAD
> `684c0b0bfcfe28c896653c67acd09be223778fe8` in this review-fix
> session (no replica run available); merge remains blocked as
> Phase-0/W1 proof until a fresh-install re-drill (install ->
> `set_reviewer_allowed` -> submit -> flush -> verify) is executed
> and receipted in `W1-RECEIPT.md`. Host unit tests (incl. the
> round-10 F-40/F-41 regressions) are not that proof.
> Round-11 (F-9): still NOT executed or receipted at reviewed HEAD in
> this session (no replica/network run); merge remains blocked as
> Phase-0/W1 proof until that fresh-install re-drill is executed and
> receipted — do not cite host unit tests as that proof.
>
> Round-13 (F-64): still NOT executed or receipted at reviewed HEAD
> `a6161ad975340f5aa52d849f6dc4278c2e655b9e` in this review-fix session
> (no replica run). Explicit `(vec principal)` init/candid decode,
> empty/anonymous/management controller rejection, fail-closed
> allowlist, `set_reviewer_allowed`, and submit/flush/verify on a real
> replica remain unproven; host tests and the historical pre-fix
> transcript do not prove that path. Do not merge as W1/Phase-0 proof
> until that drill is run and receipted here.
>
> Round-12 (F-26): still NOT executed or receipted at reviewed HEAD
> `b4317ea83a04ba81c7eb4d713e772a0569b92f10` in this session (no
> replica/network run available; shell execution disabled); merge
> remains blocked as Phase-0/W1 proof until a fresh-install re-drill
> (install with `(vec principal)` argument ->
> `set_reviewer_allowed` -> submit -> flush -> verify, incl.
> fail-closed allowlist) is executed on a real replica and receipted
> in `W1-RECEIPT.md` — do not cite host unit tests or the historical
> pre-fix drill as that proof.

Phase 0 (W1) runs entirely on a local ICP replica. Mainnet is W3, gated on
Ove's cycles funding act (D1) with Ove as sole controller (D3), in shadow
(witness) mode (D4).
