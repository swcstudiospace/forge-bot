#!/bin/bash
# Forge x ICP W2 — Cognitive Nexus pilot bring-up, one clean pass.
# Idempotent by construction: wipes the pilot DB and rebuilds it.
# set -e/pipefail: any failed step (bootstrap, probe, bind, seed) aborts
# the run instead of being discarded by a pipe to head.
set -eu -o pipefail
H=$HOME/src/repos/anda-db/target/release/forge-nexus-host
D=$HOME/forge-icp-nexus/db
K=$HOME/src/repos/Forge/nexus-host/kip
LOG=$HOME/forge-icp-stage/pilot-run.log
mkdir -p "$(dirname "$LOG")"
exec > >(tee "$LOG") 2>&1

# The host must run only while the pilot server is stopped: the server
# holds the single-writer lock (.anda-nexus-writer.lock) in $D, and
# wiping/writing under a live server risks corruption or divergence.
if [ -e "$D/.anda-nexus-writer.lock" ]; then
  echo "ERROR: $D/.anda-nexus-writer.lock present — pilot server appears running; stop it before re-running run-pilot.sh" >&2
  exit 1
fi

# Binds and seed params hardcode C-1..C-8 by creation order, so verify
# each CREATE CONCEPT probe actually yielded its expected id before use.
check_id() {
  case "$2" in
    *"$1"*) ;;
    *) echo "ERROR: expected concept id $1 in probe output, got: $2" >&2; exit 1 ;;
  esac
}

echo "=== wipe + bootstrap ==="
rm -rf "$D"; mkdir -p "$D"
$H bootstrap --db "$D"

echo "=== actor concepts ==="
n=1
for a in forge cosmo ove; do
  out=$($H probe --db "$D" --as system --file "$K/actor-$a.kip")
  echo "$out"
  check_id "C-$n" "$out"
  n=$((n + 1))
done

echo "=== bindings (class=self, assurance=verified) ==="
$H bind --db "$D" --principal forge --actor C-1
$H bind --db "$D" --principal cosmo --actor C-2
$H bind --db "$D" --principal ove   --actor C-3

echo "=== taxonomy classes ==="
out=$($H probe --db "$D" --as system --file "$K/classes.kip")
echo "$out"
for n in 4 5 6 7 8; do check_id "C-$n" "$out"; done

echo "=== draft predicates ==="
for p in must-satisfy classified-as has-gate-state runs-on lacks-capability; do
  $H probe --db "$D" --as system --file "$K/def-$p.kip"
done

echo "=== seed assertions (as forge) ==="
for i in 1 2 3 4; do
  case $i in
    1) f=seed-1-canonical-order;; 2) f=seed-2-branch-protection;;
    3) f=seed-3-avx2;; 4) f=seed-4-review-runners;;
  esac
  echo "-- $f --"
  $H probe --db "$D" --as forge --file "$K/$f.kip" --params "$K/seed-$i.params.json"
done
echo "=== PILOT RUN DONE ==="
