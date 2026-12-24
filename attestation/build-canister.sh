#!/usr/bin/env bash
# Build the attestation canister wasm. Run from the attestation/ directory.
set -euo pipefail
# F-48: never source an arbitrary host env file (/data/dev/env.sh was a
# supply-chain vector in CI/prod builds). Callers export vars explicitly.
cd "$(dirname "$0")"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
case "$CARGO_TARGET_DIR" in
  /*) ;;
  *) CARGO_TARGET_DIR="$PWD/$CARGO_TARGET_DIR" ;;
esac
cargo build --locked --target wasm32-unknown-unknown --release -p forge-attestation-canister
cp "$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/forge_attestation_canister.wasm" ./forge-attestation.wasm
ls -la ./forge-attestation.wasm
