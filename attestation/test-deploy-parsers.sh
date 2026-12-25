#!/bin/bash
# Origin: wanda
# Fixture tests for the security-critical parsers in deploy-mainnet.sh
# (principal_crc_ok, ledger e8s, icp-cli version token, canister-id
# extraction). Extracts the parser functions verbatim from
# deploy-mainnet.sh; needs no icp-cli and no network.
# Run: bash attestation/test-deploy-parsers.sh
set -u
cd "$(dirname "$0")" || exit
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
PARSERS="$TMP_DIR/parsers.sh"
: >"$PARSERS"
for fn in principal_crc_ok canonical_principal parse_ledger_e8s icp_version_token extract_canister_id fresh_canister_replies verify_sole_controller icp_binary_ok; do
  awk -v fn="$fn" '
    $0 ~ ("^" fn "\\(\\)") { in_fn = 1 }
    in_fn { print }
    in_fn && /^\}/ { exit }
  ' deploy-mainnet.sh >>"$PARSERS"
done
# shellcheck disable=SC1090
. "$PARSERS"
for fn in principal_crc_ok canonical_principal parse_ledger_e8s icp_version_token extract_canister_id fresh_canister_replies verify_sole_controller icp_binary_ok; do
  declare -F "$fn" >/dev/null || {
    echo "FAIL: $fn not found in deploy-mainnet.sh" >&2; exit 1
  }
done

fails=0
check_eq() {
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1 (want [$2], got [$3])" >&2
    fails=$((fails + 1))
  fi
}
check_ok() {
  local desc=$1; shift
  if "$@" >/dev/null 2>&1; then echo "ok: $desc"; else
    echo "FAIL: $desc (expected success)" >&2
    fails=$((fails + 1))
  fi
}
check_fail() {
  local desc=$1; shift
  if "$@" >/dev/null 2>&1; then
    echo "FAIL: $desc (expected failure)" >&2
    fails=$((fails + 1))
  else echo "ok: $desc"; fi
}

FORGE_P="6wokf-jbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqe"
LEDGER_ID="ryjl3-tyaaa-aaaaa-aaaba-cai"

# principal_crc_ok: valid, checksum, canonical-form cases.
check_ok "crc accepts Forge principal" principal_crc_ok "$FORGE_P"
check_ok "crc accepts ledger principal" principal_crc_ok "$LEDGER_ID"
check_ok "crc accepts management principal" principal_crc_ok "aaaaa-aa"
check_fail "crc rejects checksum typo" principal_crc_ok "6wokf-jbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqa"
check_fail "crc rejects non-canonical trailing a" principal_crc_ok "${FORGE_P}a"
check_fail "crc rejects uppercase" principal_crc_ok "6WOKF-JBQO4-IRVO6-SUIUH-T25YS-5RG2Q-CSSSC-NTUMN-OPC2F-FUR7D-LQE"
check_fail "crc rejects mis-grouped hyphens" principal_crc_ok "6wokfjbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqe"

# parse_ledger_e8s
check_eq "ledger single amount" "300000000" "$(parse_ledger_e8s 'reply (record { e8s = 300_000_000 })')"
check_eq "ledger zero amount" "0" "$(parse_ledger_e8s 'e8s = 0')"
check_fail "ledger no amount" parse_ledger_e8s "no amount here"
check_fail "ledger two amounts" parse_ledger_e8s "e8s = 1 e8s = 2"

# icp_version_token
check_eq "version pinned" "1.11.0" "$(icp_version_token 'icp 1.11.0 (abc123)')"
check_eq "version rc suffix kept" "1.11.0-rc1" "$(icp_version_token 'icp 1.11.0-rc1')"
check_eq "version 11.11.0 token" "11.11.0" "$(icp_version_token 'icp 11.11.0')"
VERSION_FIXTURE=$(printf 'other tool 9.9.9\nicp version 1.11.0\n')
check_eq "version anchored to icp line" "1.11.0" "$(icp_version_token "$VERSION_FIXTURE")"
check_eq "version from another tool is ignored" "" "$(icp_version_token 'other 1.11.0')"

# FORGE_ACCOUNT must be the ledger account of FORGE_PRINCIPAL:
# CRC32(h) || h, h = SHA-224("\x0Aaccount-id" || principal || 32 zero bytes).
DERIVED=$(python3 -I - "$FORGE_P" <<'EOS'
import base64, hashlib, sys, zlib
text = sys.argv[1].replace("-", "").upper()
principal = base64.b32decode(text + "=" * (-len(text) % 8))[4:]
digest = hashlib.sha224(b"\x0aaccount-id" + principal + bytes(32)).digest()
print(zlib.crc32(digest).to_bytes(4, "big").hex() + digest.hex())
EOS
)
check_eq "FORGE_ACCOUNT derives from FORGE_PRINCIPAL" "$DERIVED" "$(sed -n 's/^FORGE_ACCOUNT="\(.*\)"$/\1/p' deploy-mainnet.sh)"

# extract_canister_id, which excludes the deploying principals that the script names.
OTHER_ID="rrkah-fqaaa-aaaaa-aaaaq-cai"
export FORGE_PRINCIPAL OVE_PRINCIPAL="$OTHER_ID"
FORGE_PRINCIPAL=$(sed -n 's/^FORGE_PRINCIPAL="\(.*\)"$/\1/p' deploy-mainnet.sh)
check_eq "canister id next to the Forge principal" "$LEDGER_ID" "$(extract_canister_id "$LEDGER_ID $FORGE_PRINCIPAL")"
check_eq "canister id next to the Ove principal" "$LEDGER_ID" "$(extract_canister_id "$LEDGER_ID $OTHER_ID")"
check_eq "canister id labelled" "$LEDGER_ID" "$(extract_canister_id "canister id: $LEDGER_ID")"
CREATE_JSON="{\"controller\":\"$FORGE_P\",\"canister_id\":\"$LEDGER_ID\"}"
check_eq "canister id JSON after controller" "$LEDGER_ID" "$(extract_canister_id "$CREATE_JSON")"
check_eq "canister id bare sole token" "$LEDGER_ID" "$(extract_canister_id "$LEDGER_ID")"
OVE_PRINCIPAL=none
check_fail "canister id bare two tokens" extract_canister_id "$LEDGER_ID $OTHER_ID"
check_fail "canister id empty reply" extract_canister_id ""
check_eq "canister id skips a principal after a warning" "$LEDGER_ID" \
  "$(extract_canister_id "$(printf 'warning: canister id lookup slow for %s\ncanister id: %s\n' "$FORGE_P" "$LEDGER_ID")")"

# fresh_canister_replies
ZERO_ROOT=$(printf '%064d' 0)
check_ok "fresh replies accepted" fresh_canister_replies '(0 : nat64)' "(\"$ZERO_ROOT\")"
check_fail "non-zero count refused" fresh_canister_replies '(10 : nat64)' "(\"$ZERO_ROOT\")"
check_fail "non-genesis root refused" fresh_canister_replies '(0 : nat64)' "(\"${ZERO_ROOT%0}1\")"

# verify_sole_controller against a stub icp-cli replaying a status fixture.
cat >"$TMP_DIR/fake-icp" <<'EOS'
#!/bin/sh
cat "$FAKE_STATUS_FILE"
EOS
chmod +x "$TMP_DIR/fake-icp"
# The sourced functions read these.
export ICP_CLI="$TMP_DIR/fake-icp" CANISTER_ID="$LEDGER_ID" OVE_PRINCIPAL="$FORGE_P"
printf 'Controllers:\n  %s\n  updated_at: 2026-01-01\nModule hash: abc\n' "$FORGE_P" >"$TMP_DIR/status-block"
export FAKE_STATUS_FILE="$TMP_DIR/status-block"
check_ok "sole controller block ends at indented non-principal line" verify_sole_controller
printf 'Controller: %s\n  updated_at: 2026-01-01\n' "$FORGE_P" >"$TMP_DIR/status-inline"
export FAKE_STATUS_FILE="$TMP_DIR/status-inline"
check_ok "sole controller inline header ignores indented lines" verify_sole_controller
printf 'Controllers:\n  %s\n  %s\n' "$FORGE_P" "$LEDGER_ID" >"$TMP_DIR/status-two"
export FAKE_STATUS_FILE="$TMP_DIR/status-two"
check_fail "sole controller block with two controllers refused" verify_sole_controller
printf 'Controller: %s\n  %s\n' "$FORGE_P" "$LEDGER_ID" >"$TMP_DIR/status-inline-two"
export FAKE_STATUS_FILE="$TMP_DIR/status-inline-two"
check_fail "a second controller after an inline header is refused" verify_sole_controller
printf 'Controllers:\n  %s, %s\n' "$FORGE_P" "$LEDGER_ID" >"$TMP_DIR/status-one-line"
export FAKE_STATUS_FILE="$TMP_DIR/status-one-line"
check_fail "two controllers on one continuation line refused" verify_sole_controller
printf 'Controller: %sABC\n' "$FORGE_P" >"$TMP_DIR/status-glued"
export FAKE_STATUS_FILE="$TMP_DIR/status-glued"
check_fail "sole controller with glued text refused" verify_sole_controller

# icp_binary_ok: only the binary whose hash is pinned may run.
printf 'genuine' >"$TMP_DIR/icp-genuine"
printf 'trojan' >"$TMP_DIR/icp-trojan"
ICP_CLI_SHA256=$(sha256sum "$TMP_DIR/icp-genuine" | cut -d' ' -f1)
export ICP_CLI_SHA256
check_ok "pinned icp binary accepted" icp_binary_ok "$TMP_DIR/icp-genuine"
check_fail "other icp binary refused" icp_binary_ok "$TMP_DIR/icp-trojan"
check_fail "missing icp binary refused" icp_binary_ok "$TMP_DIR/icp-absent"

if [ "$fails" -ne 0 ]; then
  echo "$fails fixture check(s) FAILED" >&2
  exit 1
fi
echo "all deploy parser fixture checks passed"
