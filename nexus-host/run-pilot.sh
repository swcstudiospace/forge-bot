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
# Pre-flight BEFORE any destructive step: verify the host binary and
# the KIP directory exist, so a wrong-layout checkout fails here
# instead of destroying the existing pilot DB at $D and then failing.
[ -x "$H" ] || { echo "ERROR: host binary not executable: $H" >&2; exit 1; }
[ -d "$K" ] || { echo "ERROR: KIP directory not found: $K" >&2; exit 1; }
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
# each CREATE CONCEPT probe actually yielded its expected id before
# use. Exact-token match only: C-1 must not match C-10. $3 (optional)
# is the expected concept name, verifying the name-to-id mapping.
check_id() {
  if ! printf '%s\n' "$2" | grep -Eq "(^|[^A-Za-z0-9-])$1([^A-Za-z0-9-]|$)"; then
    echo "ERROR: expected concept id $1 (exact token) in probe output, got: $2" >&2; exit 1
  fi
  if [ -n "${3:-}" ] && ! printf '%s\n' "$2" | grep -Fq -- "$3"; then
    echo "ERROR: expected concept name '$3' for $1 in probe output, got: $2" >&2; exit 1
  fi
}

# Classes are created in one statement: verify the ids AND the names
# each appear in exactly the expected creation order (first-occurrence
# order, duplicates ignored), so C-4..C-8 map to the intended classes.
check_classes_ordered() {
  local ids names
  ids=$(printf '%s\n' "$1" | grep -oE 'C-[0-9]+' | awk '!seen[$0]++' || true)
  names=$(printf '%s\n' "$1" | grep -oE 'class: [^"]+' | awk '!seen[$0]++' || true)
  if [ "$ids" != "$(printf 'C-%s\n' 4 5 6 7 8)" ]; then
    echo "ERROR: class concept ids out of order (expected C-4 C-5 C-6 C-7 C-8), got: $ids" >&2; exit 1
  fi
  if [ "$names" != "$(printf '%s\n' 'class: codebase invariant' 'class: recurring defect pattern' 'class: repo convention' 'class: tooling fact' 'class: gate state')" ]; then
    echo "ERROR: class concept names out of order, got: $names" >&2; exit 1
  fi
}

echo "=== wipe + bootstrap ==="
rm -rf "$D"; mkdir -p "$D"
$H bootstrap --db "$D"

echo "=== actor concepts ==="
n=1
for spec in 'forge|Forge (Duet review leg)' 'cosmo|Cosmo (Super Intelligence)' 'ove|Ove (owner)'; do
  a=${spec%%|*}; name=${spec#*|}
  out=$($H probe --db "$D" --as system --file "$K/actor-$a.kip")
  echo "$out"
  check_id "C-$n" "$out" "$name"
  n=$((n + 1))
done

echo "=== bindings (class=self, assurance=verified) ==="
$H bind --db "$D" --principal forge --actor C-1
$H bind --db "$D" --principal cosmo --actor C-2
$H bind --db "$D" --principal ove   --actor C-3

echo "=== taxonomy classes ==="
out=$($H probe --db "$D" --as system --file "$K/classes.kip")
echo "$out"
check_classes_ordered "$out"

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
