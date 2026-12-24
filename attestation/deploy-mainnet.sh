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

# A valid ICP principal is base32(CRC32(blob) || blob): its first 4
# decoded bytes are the big-endian CRC32 (IEEE) of the rest. Shape
# alone (regex below) accepts checksum-invalid typos; verify the CRC.
principal_crc_ok() {
  local joined=${1//-/} acc=0 accbits=0 i c v byte crc=4294967295 n k c2 idx expected
  local -a bytes=() table=()
  for ((i = 0; i < ${#joined}; i++)); do
    c=${joined:i:1}
    case $c in
      [a-z]) v=$(( $(printf '%d' "'$c") - 97 )) ;;
      [2-7]) v=$(( $(printf '%d' "'$c") - 50 + 26 )) ;;
      *) return 1 ;;
    esac
    acc=$(( ((acc << 5) | v) & ((1 << (accbits + 5)) - 1) ))
    accbits=$((accbits + 5))
    while [ "$accbits" -ge 8 ]; do
      byte=$(( (acc >> (accbits - 8)) & 0xFF ))
      bytes+=("$byte")
      accbits=$((accbits - 8))
      acc=$(( acc & ((1 << accbits) - 1) ))
    done
  done
  [ "$acc" -eq 0 ] || return 1
  [ "${#bytes[@]}" -ge 4 ] || return 1
  for ((n = 0; n < 256; n++)); do
    c2=$n
    for ((k = 0; k < 8; k++)); do
      if [ $((c2 & 1)) -ne 0 ]; then c2=$(( 0xEDB88320 ^ (c2 >> 1) )); else c2=$((c2 >> 1)); fi
    done
    table[n]=$c2
  done
  for ((i = 4; i < ${#bytes[@]}; i++)); do
    idx=$(( (crc ^ bytes[i]) & 0xFF ))
    crc=$(( table[idx] ^ (crc >> 8) ))
  done
  crc=$((crc ^ 4294967295))
  expected=$(( (bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3] ))
  [ "$crc" -eq "$expected" ]
}

if [ -z "${OVE_PRINCIPAL:-}" ]; then
  echo "REFUSED: OVE_PRINCIPAL is not set (D3 — Ove is sole controller)." >&2
  exit 2
fi
if [ "$OVE_PRINCIPAL" = "$FORGE_PRINCIPAL" ]; then
  echo "REFUSED: OVE_PRINCIPAL equals FORGE_PRINCIPAL (D3 — Forge must never be a controller)." >&2
  exit 2
fi
if ! printf '%s' "$OVE_PRINCIPAL" | grep -Eq '^([a-z0-9]{5}-){4,}[a-z0-9]{1,5}$' \
   || ! principal_crc_ok "$OVE_PRINCIPAL"; then
  echo "REFUSED: OVE_PRINCIPAL is not a valid ICP principal (lowercase base32 groups separated by '-', CRC32 checksum over the blob)." >&2
  exit 2
fi

# Verify CANISTER_ID's controller set is exactly {OVE_PRINCIPAL} (D3).
# Returns non-zero on any other/multiple/missing controllers. NOTE:
# after `create --with-icp 2` this runs too late to prevent the ~2 ICP
# conversion spend — it prevents installing into a wrongly-controlled
# canister (callers delete it best-effort and abort). The pre-spend
# guard is the --help check at the create site below.
verify_sole_controller() {
  local status controllers
  status=$("$ICP_CLI" canister status --network ic "$CANISTER_ID")
  echo "canister status for $CANISTER_ID:"
  echo "$status"
  controllers=$(printf '%s\n' "$status" | awk '
    /^Controllers?:/ {in_list=1; sub(/^[^:]*:[[:space:]]*/, ""); if (length($0)) print}
    in_list && /^[[:space:]]/ {print}
    in_list && /^[^[:space:]]/ && !/^Controllers?:/ {in_list=0}
  ' | grep -oE '[a-z0-9]{5}(-[a-z0-9]{5})+(-[a-z0-9]{1,5})?' || true)
  if [ "$controllers" != "$OVE_PRINCIPAL" ]; then
    echo "REFUSED: controllers are not exactly OVE_PRINCIPAL (got: ${controllers:-<none>})." >&2
    return 1
  fi
  echo "sole controller verified: $OVE_PRINCIPAL"
}

# Abort on an unverified controller set: best-effort delete so no
# wrongly-controlled canister is left behind, then exit 4. The ICP
# already converted to cycles by create is not recoverable.
abort_unverified_controller() {
  echo "REFUSED: deleting unverified canister $CANISTER_ID (best-effort; converted ICP is not recoverable)." >&2
  "$ICP_CLI" canister delete --network ic "$CANISTER_ID" >/dev/null 2>&1 || true
  exit 4
}

"$ICP_CLI" identity default forge-mainnet >/dev/null
ACTUAL="$("$ICP_CLI" identity principal)"
if [ "$ACTUAL" != "$FORGE_PRINCIPAL" ]; then
  echo "REFUSED: identity principal $ACTUAL != expected Forge principal." >&2
  exit 2
fi
echo "identity ok: $ACTUAL"

# Ledger balance of the legacy account, queried on-canister.
VEC=$(echo "$FORGE_ACCOUNT" | sed 's/../0x&;/g' | sed 's/;$//' | tr ';' ' ')
if ! BALANCE_RAW="$("$ICP_CLI" canister call --network ic "$LEDGER" account_balance \
  "(record { account = vec { $VEC } })" 2>/dev/null)"; then
  echo "REFUSED: ledger account_balance call failed — cannot confirm funding (distinct from a zero balance)." >&2
  exit 3
fi
echo "ledger account_balance reply: $BALANCE_RAW"
N_MATCHES=$(printf '%s\n' "$BALANCE_RAW" | grep -oE 'e8s = [0-9_]+' | wc -l | tr -d ' ' || true)
if [ "$N_MATCHES" != "1" ]; then
  echo "REFUSED: expected exactly one 'e8s = N' amount in ledger reply, got $N_MATCHES." >&2
  exit 3
fi
E8S=$(printf '%s\n' "$BALANCE_RAW" | grep -oE 'e8s = [0-9_]+' | grep -oE '[0-9_]+' | tr -d '_')
case $E8S in
  ''|*[!0-9]*) echo "REFUSED: could not parse a numeric e8s balance from ledger reply." >&2; exit 3 ;;
esac
# Require at least 2.1 ICP (210_000_000 e8s) before attempting creation.
if [ "$E8S" -lt 210000000 ]; then
  echo "REFUSED: Forge account holds $E8S e8s (< 2.1 ICP). Funding (D1) has not landed." >&2
  exit 3
fi

# Build the wasm fresh from this tree, then create + install.
./build-canister.sh
# Pre-spend guard: refuse BEFORE `create --with-icp 2` spends ~2 ICP if
# this icp-cli build does not honour --controller (e.g. would silently
# add the Forge caller as a controller). Post-create verification can
# only prevent install, not the spend.
CREATE_HELP=$("$ICP_CLI" canister create --help 2>&1 || true)
for need_flag in --controller --with-icp; do
  case $CREATE_HELP in
    *"$need_flag"*) ;;
    *) echo "REFUSED: icp-cli canister create lacks $need_flag support; refusing to spend ~2 ICP on an unverifiable create." >&2; exit 4 ;;
  esac
done
# Create detached so install targets the verified new canister id, never a
# name-resolved (possibly pre-existing, differently-controlled) canister.
# No `|| true`: under set -e a failed create aborts here.
CREATE_OUT=$("$ICP_CLI" canister create --network ic --detached \
  --controller "$OVE_PRINCIPAL" \
  --with-icp 2 --cycles 2000000000000)
echo "create reply: $CREATE_OUT"
CANISTER_ID=$(printf '%s\n' "$CREATE_OUT" | grep -oE '[a-z0-9]{5}(-[a-z0-9]{5})+(-[a-z0-9]{1,5})?' | head -n 1 || true)
if [ -z "${CANISTER_ID:-}" ]; then
  echo "REFUSED: could not parse a canister id from the create reply." >&2
  exit 4
fi
echo "created canister: $CANISTER_ID"
if ! verify_sole_controller; then abort_unverified_controller; fi
"$ICP_CLI" canister install --network ic "$CANISTER_ID" \
  --wasm forge-attestation.wasm --mode install
if ! verify_sole_controller; then abort_unverified_controller; fi

echo "--- smoke test ---"
"$ICP_CLI" canister call --network ic "$CANISTER_ID" count '()'
"$ICP_CLI" canister call --network ic "$CANISTER_ID" log_root '()'
echo "DEPLOY DONE — canister id $CANISTER_ID; record it in the W3 receipt."
