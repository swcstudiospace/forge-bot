#!/bin/bash
# Forge x ICP — W3 mainnet deployment of the attestation canister.
#
# Preconditions (ALL must hold; the script refuses otherwise):
#   1. Ove has funded Forge's ICP ledger account (the D1 owner act):
#        account (legacy AccountIdentifier, ic-agent canonical):
#          6690e8ee7aa7ed3a1a0e8fc87958c890a85cba324781f78bb7868a0002391c8f1b93bb36
#        belonging to Forge principal
#          6wokf-jbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqe
#      Recommended funding: 3 ICP (creation converts ~2 ICP via CMC at
#      deploy time; the rest stays as the identity's operating float).
#   2. OVE_PRINCIPAL is set to Ove's ICP principal (D3: sole controller).
#
# What it does:
#   - Verifies the ledger balance of Forge's account ON THE LEDGER
#     CANISTER (ground truth, not a local derivation).
#   - Creates the canister on mainnet with --with-icp conversion,
#     controller = OVE_PRINCIPAL ONLY (Forge is never a controller, D3).
#   - Installs the W1-built wasm, smoke-tests count() + log_root().
#   - Prints the canister id. Shadow/witness mode per D4: nothing in
#     Forge gates on this canister during the pilot.
#
# Blackholing (D3, after the pilot proves out) is a separate WZ step,
# NOT part of this script.
set -euo pipefail

FORGE_PRINCIPAL="6wokf-jbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqe"
FORGE_ACCOUNT="6690e8ee7aa7ed3a1a0e8fc87958c890a85cba324781f78bb7868a0002391c8f1b93bb36"
LEDGER="ryjl3-tyaaa-aaaaa-aaaba-cai"
ICP_CLI="${ICP_CLI:-$HOME/bin/icp}"
cd "$(dirname "$0")"

if [ -z "${OVE_PRINCIPAL:-}" ]; then
  echo "REFUSED: OVE_PRINCIPAL is not set (D3 — Ove is sole controller)." >&2
  exit 2
fi

"$ICP_CLI" identity default forge-mainnet >/dev/null
ACTUAL="$("$ICP_CLI" identity principal)"
if [ "$ACTUAL" != "$FORGE_PRINCIPAL" ]; then
  echo "REFUSED: identity principal $ACTUAL != expected Forge principal." >&2
  exit 2
fi
echo "identity ok: $ACTUAL"

# Ledger balance of the legacy account, queried on-canister.
VEC=$(echo "$FORGE_ACCOUNT" | sed 's/../0x&;/g' | sed 's/;$//' | tr ';' ' ')
BALANCE_RAW="$("$ICP_CLI" canister call --network ic "$LEDGER" account_balance \
  "(record { account = vec { $VEC } })" 2>/dev/null || true)"
echo "ledger account_balance reply: $BALANCE_RAW"
E8S=$(echo "$BALANCE_RAW" | grep -oE 'e8s = [0-9_]+' | grep -oE '[0-9_]+' | tr -d '_' || true)"
E8S=${E8S:-0}
# Require at least 2.1 ICP (210_000_000 e8s) before attempting creation.
if [ "$E8S" -lt 210000000 ]; then
  echo "REFUSED: Forge account holds $E8S e8s (< 2.1 ICP). Funding (D1) has not landed." >&2
  exit 3
fi

# Build the wasm fresh from this tree, then create + install.
./build-canister.sh
"$ICP_CLI" canister create --network ic forge-attestation \
  --controller "$OVE_PRINCIPAL" \
  --with-icp 2 --cycles 2000000000000 || true
# (icp-cli creates by name inside a project environment; if the project
# has no mainnet environment, create detached and record the id:)
#   icp canister create --network ic --detached --controller "$OVE_PRINCIPAL" --with-icp 2
"$ICP_CLI" canister install --network ic forge-attestation \
  --wasm forge-attestation.wasm --mode install

echo "--- smoke test ---"
"$ICP_CLI" canister call --network ic forge-attestation count '()'
"$ICP_CLI" canister call --network ic forge-attestation log_root '()'
echo "DEPLOY DONE — record the canister id in the W3 receipt."
