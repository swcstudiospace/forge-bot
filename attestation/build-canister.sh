#!/usr/bin/env bash
# Build the attestation canister wasm. Run from the attestation/ directory.
set -euo pipefail
if [ -f /data/dev/env.sh ]; then
  # shellcheck disable=SC1091
  source /data/dev/env.sh
fi
cd "$(dirname "$0")"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
cargo build --target wasm32-unknown-unknown --release -p forge-attestation-canister
cp "$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/forge_attestation_canister.wasm" ./forge-attestation.wasm
ls -la ./forge-attestation.wasm
