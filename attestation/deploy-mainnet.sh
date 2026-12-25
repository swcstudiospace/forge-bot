#!/bin/bash
# Origin: wanda
# Forge x ICP — W3 mainnet deployment of the attestation canister.
#
# Preconditions (ALL must hold; the script refuses otherwise):
#   1. Ove has funded Forge's ICP ledger account (the D1 owner act):
#        account (legacy AccountIdentifier, ic-agent canonical):
#          1da4e8cb7e5731677fc145d78272c1218dc7dd5cea9e85dd6f449b7dad43e080
#        belonging to Forge principal
#          6wokf-jbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqe
#      Recommended funding: 3 ICP (creation converts ~2 ICP via CMC at
#      deploy time; the rest stays as the identity's operating float).
#   2. OVE_PRINCIPAL is set to Ove's ICP principal (D3: sole controller).
#   2b. Install path: canister install_code requires a CONTROLLER, and
#      Forge is deliberately not one (D3) — so the wasm is installed
#      either as an icp-cli identity holding Ove's key
#      (OVE_IDENTITY=<name>; verified pre-spend to match OVE_PRINCIPAL)
#      or, when OVE_IDENTITY is unset, by Ove himself afterwards from
#      the handoff commands this script prints. Forge never installs.
#   3. icp-cli is exactly 1.11.0 (the pinned build whose
#      --controller semantics were attested; the script exits 4
#      otherwise, after the balance check and build). $ICP_CLI must be
#      the official x86_64-linux release binary of that version: its
#      SHA-256 is checked before it is ever run (exit 4).
#   4. ICP_CONTROLLER_SOLE_VERIFIED=1, attesting that icp-cli
#      1.11.0's --controller makes Ove the SOLE controller
#      (replacing, not supplementing, the Forge caller) — verified
#      in that version's docs/source; the script exits 4 without it.
#
# What it does:
#   - Verifies the ledger balance of Forge's account ON THE LEDGER
#     CANISTER (ground truth, not a local derivation).
#   - Creates the canister on mainnet with --with-icp conversion,
#     controller = OVE_PRINCIPAL ONLY (Forge is never a controller, D3).
#   - Installs the W1-built wasm as Ove (see 2b), smoke-tests
#     count() + log_root().
#   - Prints the canister id. Shadow/witness mode per D4: nothing in
#     Forge gates on this canister during the pilot.
#
# Blackholing (D3, after the pilot proves out) is a separate WZ step,
# NOT part of this script.
set -euo pipefail

FORGE_PRINCIPAL="6wokf-jbqo4-irvo6-suiuh-t25ys-5rg2q-csssc-ntumn-opc2f-fur7d-lqe"
FORGE_ACCOUNT="1da4e8cb7e5731677fc145d78272c1218dc7dd5cea9e85dd6f449b7dad43e080"
LEDGER="ryjl3-tyaaa-aaaaa-aaaba-cai"
ICP_CLI="${ICP_CLI:-$HOME/bin/icp}"
# `icp` inside icp-cli-x86_64-unknown-linux-gnu.tar.xz of dfinity/icp-cli v1.11.0. Every
# later check (version, help, canister status) is the binary's own word.
ICP_CLI_SHA256="602c3be79c0272b41bab413af51d609efaab911490f3b4a671097bffc753a3f1"
cd "$(dirname "$0")"

icp_binary_ok() {
  printf '%s  %s\n' "$ICP_CLI_SHA256" "$1" | sha256sum -c --status - 2>/dev/null
}

# A valid ICP principal is base32(CRC32(blob) || blob): its first 4
# decoded bytes are the big-endian CRC32 (IEEE) of the rest. Shape
# alone (regex below) accepts checksum-invalid typos; verify the CRC.
principal_crc_ok() {
  local joined=${1//-/} acc=0 accbits=0 i c v byte crc=4294967295 n k c2 idx expected canon="" chunk pos before
  local -a bytes=() table=()
  # RFC4648 base32 alphabet index (a=0..z=25, 2=26..7=31) by pure-bash
  # prefix length: locale-independent, unlike printf '%d' "'$c"
  # ordinals. A char absent from the alphabet leaves the whole
  # alphabet as prefix (length 32) and fails the range check.
  local alphabet="abcdefghijklmnopqrstuvwxyz234567"
  for ((i = 0; i < ${#joined}; i++)); do
    c=${joined:i:1}
    before=${alphabet%%"$c"*}
    v=${#before}
    [ "$v" -lt 32 ] || return 1
    # Invariant: accbits < 8 here (loop below drains to <8 each
    # iteration), so accbits+5 < 13 and the mask cannot overflow.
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
  # Canonical length: a canonical encoding leaves <5 padding bits.
  # Appending 'a' (five zero bits) to a principal with <=2 leftover
  # bits leaves bytes/CRC/acc unchanged but pushes accbits to >=5;
  # such non-canonical text can never match the printed principal.
  [ "$accbits" -lt 5 ] || return 1
  # Re-encode byte-for-byte: strip hyphens and regroup into canonical
  # 5-char groups with the canonical final group. Any mis-grouped or
  # over-padded spelling (e.g. a trailing 'a' shifting the final
  # group) fails here instead of passing CRC yet mismatching the
  # canonical principal icp-cli prints.
  for ((pos = 0; pos < ${#joined}; pos += 5)); do
    chunk=${joined:pos:5}
    if [ -n "$canon" ]; then canon="$canon-$chunk"; else canon="$chunk"; fi
  done
  [ "$canon" = "$1" ] || return 1
  # Blob (decoded minus the 4-byte CRC) is 0..=29 bytes, so the
  # decoded total is 4..=33 bytes (53 chars max). The 0-byte blob
  # is the management canister (aaaaa-aa); >29 bytes is over-long.
  if [ "${#bytes[@]}" -lt 4 ] || [ "${#bytes[@]}" -gt 33 ]; then return 1; fi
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
# Canonical grouping for any valid blob length: full 5-char groups
# separated by '-', then a final 1..5-char group (e.g. aaaaa-aa for
# the 0-byte blob, up to 53 chars / 29-byte blob, capped in
# principal_crc_ok); the old {4,} requirement refused short blobs.
if ! grep -Eq '^([a-z2-7]{5}-)*[a-z2-7]{1,5}$' <<<"$OVE_PRINCIPAL" \
   || ! principal_crc_ok "$OVE_PRINCIPAL"; then
  echo "REFUSED: OVE_PRINCIPAL is not a valid ICP principal (lowercase base32 groups separated by '-', CRC32 checksum over the blob)." >&2
  exit 2
fi
# aaaaa-aa is the management canister (0-byte blob) and 2vxsx-fae is
# the anonymous principal: neither can sign, so neither can be the
# signing sole controller. Refuse pre-spend instead of discovering
# the mismatch only after create has spent ~2 ICP.
case $OVE_PRINCIPAL in
  aaaaa-aa|2vxsx-fae)
    echo "REFUSED: OVE_PRINCIPAL=$OVE_PRINCIPAL is a non-signing special principal (management/anonymous) and cannot be a signing sole controller." >&2
    exit 2 ;;
esac
# A signing identity principal has a 29-byte blob (53 hyphen-stripped
# chars, decoded 33 bytes incl. CRC). Shorter CRC-valid principals
# (0/1-byte blobs, incl. the specials above) are typo-shaped principal
# strings nobody can sign with as Ove; refuse them pre-spend instead
# of spending ~2 ICP creating a canister under an uncontrollable one.
OVE_JOINED=${OVE_PRINCIPAL//-/}
if [ "${#OVE_JOINED}" -ne 53 ]; then
  echo "REFUSED: OVE_PRINCIPAL is not a full-length (29-byte-blob / 53-char) signing principal; short-blob principals are refused pre-spend." >&2
  exit 2
fi

# Verify CANISTER_ID's controller set is exactly {OVE_PRINCIPAL} (D3).
# Returns non-zero on any other/multiple/missing controllers. NOTE:
# after `create --with-icp 2` this runs too late to prevent the ~2 ICP
# conversion spend — it prevents installing into a wrongly-controlled
# canister (callers delete it best-effort and abort). The pre-spend
# guard at the create site below is stronger than a --help check: it
# pins the icp-cli build and requires an explicit attestation that
# that build's --controller is sole-controller, before any spend.
# Canonical spelling (5-char groups, canonical final group) of a
# principal in any grouping, or '' for empty input.
canonical_principal() {
  local joined=${1//-/} out="" pos chunk
  # Strip ALL whitespace (incl. newlines from a multi-token controllers
  # string) before regrouping, so a stray newline cannot survive into
  # the comparison and false-mismatch a valid sole controller.
  joined=$(printf '%s' "$joined" | tr -d '[:space:]')
  joined=${joined,,}
  for ((pos = 0; pos < ${#joined}; pos += 5)); do
    chunk=${joined:pos:5}
    if [ -n "$out" ]; then out="$out-$chunk"; else out="$chunk"; fi
  done
  printf '%s' "$out"
}

# --- Security-critical reply parsers (fixture-tested by
# test-deploy-parsers.sh, which extracts these functions verbatim) ---

# Print the e8s amount iff the ledger reply carries exactly one
# numeric `e8s = N` amount; return 1 on zero/multiple/non-numeric.
parse_ledger_e8s() {
  local reply=$1 n e8s
  n=$(printf '%s\n' "$reply" | grep -oE 'e8s = [0-9_]+' | wc -l | tr -d ' ' || true)
  [ "$n" = "1" ] || return 1
  e8s=$(printf '%s\n' "$reply" | grep -oE 'e8s = [0-9_]+' | sed -E 's/^e8s = //' | tr -d '_')
  case $e8s in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s' "$e8s"
}

# Extract the icp-cli version token (suffix kept, so 1.11.0-rc1 and
# 11.11.0 fail the caller's exact 1.11.0 match), anchored to the icp
# line so a version-like token on another line is not taken as it.
icp_version_token() {
  local version=$1 token
  token=$(printf '%s\n' "$version" | grep -iE '\bicp\b' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^[:space:]]*' | head -n 1 || true)
  printf '%s' "$token"
}

# Extract the canister id from a create reply. A labelled id counts only when it
# follows the label directly (a warning that mentions "canister id" and then another
# principal must not win); label-less --detached output must hold exactly one
# principal. Forge's and Ove's own principals are never the new canister.
extract_canister_id() {
  local out=$1 principal='[a-z2-7]{5}(-[a-z2-7]{5})+(-[a-z2-7]{1,5})?' ids
  ids=$(printf '%s\n' "$out" | grep -oiE "canister[ _-]?id[\"']?[[:space:]]*[:=]?[[:space:]]*[\"']?$principal" | grep -oE "$principal\$" || true)
  if [ -z "$ids" ]; then
    ids=$(printf '%s\n' "$out" | grep -oE "$principal" || true)
  fi
  ids=$(printf '%s\n' "$ids" | sort -u | grep -vxF -e "${FORGE_PRINCIPAL:-none}" -e "${OVE_PRINCIPAL:-none}" \
    | while read -r _c; do principal_crc_ok "$_c" && printf '%s\n' "$_c"; done || true)
  if [ "$(printf '%s\n' "$ids" | grep -c . || true)" != "1" ]; then return 1; fi
  printf '%s' "$ids"
}

# A freshly installed canister holds no entries and the all-zero genesis root.
fresh_canister_replies() {
  local count=${1//[[:space:],]/} root=${2//[[:space:],]/} zeros
  zeros=$(printf '%064d' 0)
  [ "$count" = "(0:nat64)" ] && [ "$root" = "(\"$zeros\")" ]
}

verify_sole_controller() {
  local status controllers _attempt _ok=0
  # A failed/transient status call is NOT a verified mismatch: under
  # `if !` set -e is suppressed, so a bare assignment would yield an
  # empty status, _n=0, and a delete of a correctly-controlled
  # canister. Retry once, then return 2 (distinct from mismatch=1)
  # so the caller aborts WITHOUT deleting.
  for _attempt in 1 2; do
    if status=$("$ICP_CLI" canister status --network ic "$CANISTER_ID"); then
      _ok=1; break
    fi
  done
  if [ "$_ok" -ne 1 ]; then
    echo "REFUSED: canister status for $CANISTER_ID failed after retry (transient CLI/network failure, not a controller mismatch); canister left intact." >&2
    return 2
  fi
  echo "canister status for $CANISTER_ID:"
  echo "$status"
  # Extraction must handle every canonical form the validation
  # above accepts — full 5-char groups then a final 1..5-char group
  # (including 5-1..4-char forms such as aaaaa-aa, hence '*' not '+'
  # on the middle groups) — or a valid sole controller extracts as
  # empty and the mismatch surfaces only after create has spent.
  # icp-cli 1.11.0 prints a single-line `Controller: <principal>`
  # header (singular, possibly indented), other builds a
  # `Controllers:` block with indented continuations: match both
  # headers, inline and block forms.
  # Indented lines after either header count while they start with a
  # principal-shaped token (optional "- " bullet, then a
  # hyphenated/[a-z2-7]{7,} token), and every such token on them is
  # taken: a blank line or any other indented line (e.g. a labelled
  # "updated_at:" detail) ends the block instead of being captured as a
  # would-be controller.
  controllers=$(printf '%s\n' "$status" | awk '
    function principal(t) {return (index(t, "-") > 0 && t ~ /^[a-z2-7-]+$/) || (length(t) >= 7 && t ~ /^[a-z2-7]+$/)}
    /^[[:space:]]*Controllers?:/ {sub(/^[[:space:]]*[^:]*:[[:space:]]*/, ""); if (length($0)) print; in_list=1; next}
    in_list && /^[[:space:]]*$/ {in_list=0; next}
    in_list && /^[[:space:]]/ {
      line=$0; sub(/^[[:space:]]*(-[[:space:]]+)?/, "", line)
      n=split(line, word, /[[:space:],]+/)
      if (!principal(word[1])) {in_list=0; next}
      for (i = 1; i <= n; i++) if (principal(word[i])) print word[i]
      next
    }
    in_list && /^[^[:space:]]/ {in_list=0}
  ' | tr -s '[:space:],' '\n' | grep -E '[a-z2-7]{5}-|[a-z2-7]{7}' || true)
  # Exactly one controller token, and it must be a CRC-valid principal. Whole
  # words are checked, so a principal with anything glued to it is refused
  # rather than cut down to a valid-looking slice.
  local _n=0 _tok
  for _tok in $controllers; do
    _n=$((_n + 1))
    if ! grep -Eq '^([a-z2-7]{5}-)*[a-z2-7]{1,5}$' <<<"$_tok" \
       || ! principal_crc_ok "$_tok"; then
      echo "REFUSED: extracted controller token '${_tok}' is not a whole valid principal." >&2
      return 1
    fi
  done
  if [ "$_n" -ne 1 ]; then
    echo "REFUSED: expected exactly one controller token, got $_n (${controllers:-<none>})." >&2
    return 1
  fi
  # Compare canonical re-encodings, never raw text equality: a
  # non-canonically grouped/printed spelling must not false-mismatch.
  if [ "$(canonical_principal "$controllers")" != "$(canonical_principal "$OVE_PRINCIPAL")" ]; then
    echo "REFUSED: controllers are not exactly OVE_PRINCIPAL (got: ${controllers:-<none>})." >&2
    return 1
  fi
  echo "sole controller verified: $OVE_PRINCIPAL"
}

# Abort on an unverified controller set: best-effort delete so no
# wrongly-controlled canister is left behind, then exit 4. The ICP
# already converted to cycles by create is not recoverable. Delete
# requires a controller: forge-mainnet is deliberately NOT one, so
# deleting as Forge alone would be unauthorized (and silently
# ignored) whenever the wrong set excludes Forge. Try the Ove
# installer identity first (covers the supplemental-controller case
# where Ove is in the wrong set alongside others), then Forge, and
# report failure explicitly instead of swallowing it — a canister
# that could not be deleted is left behind for manual deletion by
# one of its actual controllers.
abort_unverified_controller() {
  echo "REFUSED: deleting unverified canister $CANISTER_ID (best-effort; converted ICP is not recoverable)." >&2
  local deleted=1 candidate _cand_principal
  local -a candidates=()
  if [ -n "${OVE_IDENTITY:-}" ]; then candidates+=("$OVE_IDENTITY"); fi
  candidates+=("forge-mainnet")
  for candidate in "${candidates[@]}"; do
    "$ICP_CLI" identity default "$candidate" >/dev/null 2>&1 || continue
    # Re-verify the Ove installer identity still maps to
    # OVE_PRINCIPAL before deleting as it: it may have been
    # deleted/renamed since the pre-spend check, and deleting as a
    # non-controller silently no-ops.
    if [ "$candidate" = "${OVE_IDENTITY:-}" ]; then
      _cand_principal=$("$ICP_CLI" identity principal 2>/dev/null || true)
      if [ "$_cand_principal" != "$OVE_PRINCIPAL" ]; then continue; fi
    fi
    if "$ICP_CLI" canister delete --network ic "$CANISTER_ID" >/dev/null 2>&1; then
      deleted=0; break
    fi
  done
  "$ICP_CLI" identity default forge-mainnet >/dev/null 2>&1 || true
  if [ "$deleted" -ne 0 ]; then
    echo "REFUSED: could not delete unverified canister $CANISTER_ID — no available identity is a controller of its actual set; it is LEFT BEHIND. Delete it manually as a controller: icp canister delete --network ic $CANISTER_ID" >&2
  fi
  exit 4
}

# Gate on verify_sole_controller distinguishing its outcomes: rc=2
# (status call failed after retry) aborts WITHOUT deleting — the
# canister may be correctly sole-Ove-controlled and deleting it
# would lose the converted cycles; rc=1 (verified mismatch) deletes
# best-effort via abort_unverified_controller.
require_sole_controller() {
  local _rc=0
  verify_sole_controller || _rc=$?
  if [ "$_rc" -eq 2 ]; then
    echo "REFUSED: sole-controller status unverified for $CANISTER_ID (status call failed after retry) — canister LEFT INTACT, not deleted; re-check manually: icp canister status --network ic $CANISTER_ID" >&2
    exit 4
  fi
  if [ "$_rc" -ne 0 ]; then abort_unverified_controller; fi
}

if ! icp_binary_ok "$ICP_CLI"; then
  echo "REFUSED: $ICP_CLI is not the pinned icp-cli 1.11.0 x86_64-linux release binary (SHA-256 mismatch); not running it." >&2
  exit 4
fi

# Restore forge-mainnet as the ambient default on EVERY exit from
# here on: under set -e a failed identity-principal call or canister
# install after switching to OVE_IDENTITY would otherwise exit
# before the happy-path restore commands, leaving Ove's identity as
# the ambient default for subsequent icp-cli commands.
restore_forge_identity() {
  "$ICP_CLI" identity default forge-mainnet >/dev/null 2>&1 || true
}
trap restore_forge_identity EXIT

"$ICP_CLI" identity default forge-mainnet >/dev/null
ACTUAL="$("$ICP_CLI" identity principal)"
if [ "$ACTUAL" != "$FORGE_PRINCIPAL" ]; then
  echo "REFUSED: identity principal $ACTUAL != expected Forge principal." >&2
  exit 2
fi
echo "identity ok: $ACTUAL"
# The funded account must be the one this identity spends from: a wrong
# FORGE_ACCOUNT would send Ove's transfer, and check its balance, elsewhere.
DERIVED_ACCOUNT=$("$ICP_CLI" identity account-id)
if [ "$DERIVED_ACCOUNT" != "$FORGE_ACCOUNT" ]; then
  echo "REFUSED: icp-cli derives account $DERIVED_ACCOUNT for this identity, not FORGE_ACCOUNT=$FORGE_ACCOUNT. Do not fund either until they agree." >&2
  exit 2
fi

# If install will run via a local Ove identity, prove NOW (pre-spend)
# that it exists and matches OVE_PRINCIPAL — discovering a mismatch
# after create would strand a canister nobody here can install into.
# Restore forge-mainnet immediately: create/CMC conversion spends
# Forge's ICP, so the paying caller must be Forge again.
if [ -n "${OVE_IDENTITY:-}" ]; then
  if ! "$ICP_CLI" identity default "$OVE_IDENTITY" >/dev/null 2>&1; then
    echo "REFUSED: OVE_IDENTITY '$OVE_IDENTITY' is not an available icp-cli identity; install_code needs the sole controller (or unset OVE_IDENTITY for the Ove handoff path)." >&2
    exit 2
  fi
  if ! OVE_ACTUAL=$("$ICP_CLI" identity principal); then
    echo "REFUSED: could not read the principal of OVE_IDENTITY '$OVE_IDENTITY'." >&2
    exit 2
  fi
  "$ICP_CLI" identity default forge-mainnet >/dev/null
  if [ "$OVE_ACTUAL" != "$OVE_PRINCIPAL" ]; then
    echo "REFUSED: OVE_IDENTITY principal $OVE_ACTUAL != OVE_PRINCIPAL; install_code would be rejected by the sole controller." >&2
    exit 2
  fi
  echo "installer identity ok: $OVE_IDENTITY ($OVE_ACTUAL)"
fi

# Ledger balance of the legacy account, queried on-canister.
VEC=$(echo "$FORGE_ACCOUNT" | sed 's/../0x&; /g' | sed 's/; $//')
if ! BALANCE_RAW="$("$ICP_CLI" canister call --network ic "$LEDGER" account_balance \
  "(record { account = vec { $VEC } })" 2>/dev/null)"; then
  echo "REFUSED: ledger account_balance call failed — cannot confirm funding (distinct from a zero balance)." >&2
  exit 3
fi
echo "ledger account_balance reply: $BALANCE_RAW"
if ! E8S=$(parse_ledger_e8s "$BALANCE_RAW"); then
  echo "REFUSED: expected exactly one numeric 'e8s = N' amount in ledger reply." >&2
  exit 3
fi
# Require at least 3 ICP (300_000_000 e8s): `--with-icp 2` converts
# ~2 ICP via CMC, and the creation fee plus any fees leave the rest
# as operating float; a bare 2.1 ICP threshold could fail mid-spend.
if [ "$E8S" -lt 300000000 ]; then
  echo "REFUSED: Forge account holds $E8S e8s (< 3 ICP; ~2 ICP is converted on create plus the CMC creation fee). Funding (D1) has not landed." >&2
  exit 3
fi

# Build the wasm fresh from this tree, then create + install.
./build-canister.sh
# Pre-spend guard: refuse BEFORE `create --with-icp 2` spends ~2 ICP
# unless this icp-cli build's --controller semantics are established.
# Presence of --controller in --help alone does NOT establish that:
# a build could list the flag yet add Ove ALONGSIDE the Forge caller
# instead of making him sole controller, and post-create verification
# can only prevent install, not recover the spend. So require, before
# any spend: (a) both flags present in help, (b) the pinned build
# (1.11.0, the version this deployment was prepared against), and
# (c) an explicit operator attestation, for that exact version,
# that its --controller replaces (not supplements) the caller —
# verified against that version's docs/source, not its --help.
CREATE_HELP=$("$ICP_CLI" canister create --help 2>&1 || true)
for need_flag in --controller --with-icp; do
  case $CREATE_HELP in
    *"$need_flag"*) ;;
    *) echo "REFUSED: icp-cli canister create lacks $need_flag support; refusing to spend ~2 ICP on an unverifiable create." >&2; exit 4 ;;
  esac
done
ICP_VERSION=$("$ICP_CLI" --version 2>&1 || true)
# Anchor to the extracted version token: an unanchored substring
# match (*1.11.0*) also passes 11.11.0, 1.11.01 and 1.11.0-rc1, none
# of which is the pinned build whose sole-controller semantics were
# attested. The token keeps any suffix, so rc/patch variants fail
# the exact match below.
# Anchor to the icp line itself: the first semver-like token anywhere
# (a date/dependency version on another line) must not be taken as the
# CLI version and refuse a valid pinned build.
ICP_VERSION_TOKEN=$(icp_version_token "$ICP_VERSION")
case $ICP_VERSION_TOKEN in
  1.11.0) ;;
  *) echo "REFUSED: icp-cli version '${ICP_VERSION:-<unknown>}' is not the pinned 1.11.0 build; refusing to spend ~2 ICP on unverified --controller semantics." >&2; exit 4 ;;
esac
if [ "${ICP_CONTROLLER_SOLE_VERIFIED:-}" != "1" ]; then
  echo "REFUSED: set ICP_CONTROLLER_SOLE_VERIFIED=1 to attest you verified icp-cli 1.11.0 treats --controller as the SOLE controller (replacing, not supplementing, the Forge caller) in its docs/source for 1.11.0. --help presence does not prove this and post-create verification is too late to prevent the ~2 ICP spend." >&2
  exit 4
fi
# The create reply is the only record of the new canister id, so keep it on disk:
# if parsing fails, the paid canister can still be found. Prove it is writable first.
CREATE_LOG="${ICP_CREATE_LOG:-$HOME/forge-icp-stage/create-reply-$(date -u +%Y%m%dT%H%M%SZ).log}"
mkdir -p "$(dirname "$CREATE_LOG")"
: >> "$CREATE_LOG"
# Create detached so install targets the verified new canister id, never a
# name-resolved (possibly pre-existing, differently-controlled) canister.
# No `|| true`: under set -e a failed create aborts here.
CREATE_OUT=$("$ICP_CLI" canister create --network ic --detached \
  --controller "$OVE_PRINCIPAL" \
  --with-icp 2 | tee -a "$CREATE_LOG")
echo "create reply (saved to $CREATE_LOG): $CREATE_OUT"
if ! CANISTER_ID=$(extract_canister_id "$CREATE_OUT") || ! principal_crc_ok "$CANISTER_ID"; then
  echo "REFUSED: could not parse a valid canister id from the create reply (explicit canister-id field, or a sole bare CRC-valid principal for --detached output); the created canister cannot be addressed by this script — recover its id from $CREATE_LOG and delete or hand it to Ove manually." >&2
  exit 4
fi
echo "created canister: $CANISTER_ID"
require_sole_controller
# install_code requires a controller; forge-mainnet deliberately is
# not one (D3), so installing as Forge would always be rejected.
# Install as Ove (local OVE_IDENTITY, pre-verified above), or hand off.
if [ -z "${OVE_IDENTITY:-}" ]; then
  echo "CREATED + sole-controller-verified canister $CANISTER_ID (not yet installed)."
  echo "Ove (sole controller) installs the wasm from his own custody:"
  echo "  icp canister install --network ic $CANISTER_ID --wasm forge-attestation.wasm --mode install --args '(vec { principal \"$OVE_PRINCIPAL\" })'"
  echo "Then smoke-test: icp canister call --query --network ic $CANISTER_ID count '()' and log_root '()', and record $CANISTER_ID in the W3 receipt."
  exit 0
fi
"$ICP_CLI" identity default "$OVE_IDENTITY" >/dev/null
INSTALLER=$("$ICP_CLI" identity principal)
if [ "$INSTALLER" != "$OVE_PRINCIPAL" ]; then
  echo "REFUSED: installer identity principal $INSTALLER != OVE_PRINCIPAL. Canister $CANISTER_ID is verified sole-Ove and left intact; Ove installs from his own custody with: icp canister install --network ic $CANISTER_ID --wasm forge-attestation.wasm --mode install --args '(vec { principal \"$OVE_PRINCIPAL\" })'" >&2
  exit 4
fi
# The canister takes its controllers at install; without them it traps.
"$ICP_CLI" canister install --network ic "$CANISTER_ID" \
  --wasm forge-attestation.wasm --mode install --args "(vec { principal \"$OVE_PRINCIPAL\" })"
"$ICP_CLI" identity default forge-mainnet >/dev/null
require_sole_controller

echo "--- smoke test ---"
# Queries: the canister takes update messages only from its controllers and reviewers, which this
# identity is not.
COUNT_REPLY=$("$ICP_CLI" canister call --query --network ic "$CANISTER_ID" count '()')
ROOT_REPLY=$("$ICP_CLI" canister call --query --network ic "$CANISTER_ID" log_root '()')
echo "count: $COUNT_REPLY"
echo "log_root: $ROOT_REPLY"
if ! fresh_canister_replies "$COUNT_REPLY" "$ROOT_REPLY"; then
  echo "REFUSED: smoke test replies are not those of a fresh canister (count 0, all-zero root); canister $CANISTER_ID is left installed for inspection." >&2
  exit 5
fi
echo "NOTE: Ove's key is still in this host's icp-cli store; remove it now: icp identity delete $OVE_IDENTITY"
echo "DEPLOY DONE — canister id $CANISTER_ID; record it in the W3 receipt."
