# W3 — Mainnet attestation deployment: PREP RECORD (prepared 2026-12-25)

Status: **prepared up to the owner switch.** Everything automatable is
done and verified; the remaining inputs/acts are Ove's alone (D1 funding
transfer + his principal for D3 sole control, plus — unless he supplies
an `OVE_IDENTITY` for the script to install as him — installing the wasm
himself from the script's handoff commands; see THE SWITCH).

## Forge's mainnet identity (created this wave)

- Principal (authoritative — read back from the canister's own
  `attested_by` field after a local-replica flush with this key, and
  matched by `icp identity principal`):
  `6wokf-jbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqe`
- ICP ledger account (legacy AccountIdentifier, canonical ic-agent
  algorithm — SHA-256 domain "account-id" over principal + zero
  subaccount, CRC32-prefixed):
  `1da4e8cb7aa7ed3a1a0e8fc87958c890a85cba324781f78bb7868a0002391c8f`
- Key custody: secp256k1 PEM held outside any repo (0600) on the
  coordinator host; imported into icp-cli as identity
  `forge-mainnet`, which is never a canister controller.
- Derivation helper: `icp_account.py` (programme stage dir), validated
  three ways (spike fixture reproduction, CLI principal match,
  on-canister attested_by match).

### Identity-derivation correction (recorded honestly)

The W1 fixtures' `reviewer_principal` label (`7nnh4-…`) was derived as
the bare SHA-224 of the SPKI — that value is the canister record's
self-declared input field only. The caller principal the canister
actually records (`attested_by`) is the 29-byte form
SHA-224(SPKI)‖0x02 (spike: `t2ikl-…`). W1's certified drill results are
unaffected (verification is over entry hashes); only the identity
label was imprecise. Mainnet values above use the authoritative form.

### Reconciled account-id note

`icp identity account-id` (icp-cli 1.11.0) displays the same canonical
truncated identifier (`1da4e8cb…`, 32 bytes) reconciled here: the
earlier 36-byte form kept the CRC32 over the full 32-byte hash, whereas
the canonical AccountIdentifier is CRC32 over the truncated 28-byte
hash followed by that truncated hash (64 hex chars) — recomputing the
CRC32 over the truncated hash yields the `1da4e8cb` prefix icp-cli
shows. The deploy script therefore checks the legacy account's balance
**on the ledger canister itself** before any spend and refuses below
threshold — ground truth governs, and a wrong destination would fail
safe (funds unspent), never silently.

## Deployment artefacts

- `attestation/deploy-mainnet.sh` (this repo): refuses unless
  OVE_PRINCIPAL is set and the ledger balance ≥ 3 ICP; creates the
  canister with `--with-icp 2` (CMC conversion inside icp-cli),
  `--controller $OVE_PRINCIPAL` as the ONLY controller (D3). Only when
  `OVE_IDENTITY` is set (an icp-cli identity for Ove, pre-verified to
  match `OVE_PRINCIPAL`) does it then install the W1 wasm and smoke-test
  `count()` + `log_root()`; with `OVE_IDENTITY` unset it creates and
  sole-controller-verifies the canister, exits 0 printing handoff
  commands, and Ove installs the wasm and smoke-tests himself.
- Cycles budget (design-note estimates): creation ≈ 100B cycles fee +
  initial funding 2T cycles ≈ 2 ICP converted; running cost at
  attestation volumes is single-digit dollars/year. Recommended
  funding: **3 ICP** to the account above (2 converted at creation,
  ~1 left as float for top-ups).

## THE SWITCH (owner-only, D1 + D3)

1. Ove sends **3 ICP** to
   `1da4e8cb7aa7ed3a1a0e8fc87958c890a85cba324781f78bb7868a0002391c8f`
2. Ove provides **his ICP principal** (from his NNS/wallet) to set as
   sole controller.
3. Coordinator's `icp-cli` is **exactly 1.11.0** (the pinned build);
   `deploy-mainnet.sh` exits 4 otherwise (after the balance check and build).
4. Coordinator sets **`ICP_CONTROLLER_SOLE_VERIFIED=1`** after verifying
   in icp-cli 1.11.0's docs/source that `--controller` is the SOLE
   controller (replacing, not supplementing, the Forge caller);
   the script exits 4 without this attestation.
5. Install path — either Ove provides an icp-cli identity holding his
   key as **`OVE_IDENTITY=<name>`** (pre-verified against
   `OVE_PRINCIPAL` before any spend), and the coordinator's
   `deploy-mainnet.sh` run installs the W1 wasm and smoke-tests it
   in the same run; **or** `OVE_IDENTITY` stays unset, the script only
   creates + sole-controller-verifies the canister and exits 0 with
   handoff commands, and Ove then installs the wasm himself from his
   own custody (the printed `icp canister install ... --mode install`
   command) and smoke-tests `count()` + `log_root()`.

On both landing, the coordinator runs `deploy-mainnet.sh`; once the
wasm is installed and smoke-tested (by the script under step 5's first
branch, or by Ove under its second), the coordinator receipts the
mainnet verification drill, and the 30-day shadow pilot clock (D4)
starts. Attestation remains witness-only until Ove's separate
D4 graduation decision after the pilot.
