#!/bin/bash
# Fixture tests for the security-critical parsers in deploy-mainnet.sh
# (principal_crc_ok, ledger e8s, icp-cli version token, canister-id
# extraction). Extracts the parser functions verbatim from
# deploy-mainnet.sh; needs no icp-cli and no network.
# Run: attestation/test-deploy-parsers.sh   (chmod +x when committing)
set -u
cd "$(dirname "$0")"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
PARSERS="$TMP_DIR/parsers.sh"
: > "$PARSERS"
for fn in principal_crc_ok canonical_principal parse_ledger_e8s icp_version_token extract_canister_id verify_sole_controller; do
  awk -v fn="$fn" '
    $0 ~ ("^" fn "\\(\\)") { in_fn = 1 }
    in_fn { print }
    in_fn && /^\}/ { exit }
  ' deploy-mainnet.sh >> "$PARSERS"
done
# shellcheck disable=SC1090
. "$PARSERS"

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
  if "$@" >/dev/null 2>&1; then echo "ok: $desc"; else echo "FAIL: $desc (expected success)" >&2; fails=$((fails + 1)); fi
}
check_fail() {
  local desc=$1; shift
  if "$@" >/dev/null 2>&1; then echo "FAIL: $desc (expected failure)" >&2; fails=$((fails + 1)); else echo "ok: $desc"; fi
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

# extract_canister_id
check_eq "canister id labelled" "$LEDGER_ID" "$(extract_canister_id "canister id: $LEDGER_ID")"
CREATE_JSON="{\"controller\":\"$FORGE_P\",\"canister_id\":\"$LEDGER_ID\"}"
check_eq "canister id JSON after controller" "$LEDGER_ID" "$(extract_canister_id "$CREATE_JSON")"
check_eq "canister id bare sole token" "$LEDGER_ID" "$(extract_canister_id "$LEDGER_ID")"
check_fail "canister id bare two tokens" extract_canister_id "$LEDGER_ID $FORGE_P"
check_fail "canister id empty reply" extract_canister_id ""

# verify_sole_controller against a stub icp-cli replaying a status fixture.
cat > "$TMP_DIR/fake-icp" <<'EOS'
#!/bin/sh
cat "$FAKE_STATUS_FILE"
EOS
chmod +x "$TMP_DIR/fake-icp"
ICP_CLI="$TMP_DIR/fake-icp"; CANISTER_ID="$LEDGER_ID"; OVE_PRINCIPAL="$FORGE_P"
printf 'Controllers:\n  %s\n  updated_at: 2026-01-01\nModule hash: abc\n' "$FORGE_P" > "$TMP_DIR/status-block"
export FAKE_STATUS_FILE="$TMP_DIR/status-block"
check_ok "sole controller block ends at indented non-principal line" verify_sole_controller
printf 'Controller: %s\n  updated_at: 2026-01-01\n' "$FORGE_P" > "$TMP_DIR/status-inline"
export FAKE_STATUS_FILE="$TMP_DIR/status-inline"
check_ok "sole controller inline header ignores indented lines" verify_sole_controller
printf 'Controllers:\n  %s\n  %s\n' "$FORGE_P" "$LEDGER_ID" > "$TMP_DIR/status-two"
export FAKE_STATUS_FILE="$TMP_DIR/status-two"
check_fail "sole controller block with two controllers refused" verify_sole_controller

if [ "$fails" -ne 0 ]; then
  echo "$fails fixture check(s) FAILED" >&2
  exit 1
fi
echo "all deploy parser fixture checks passed"
