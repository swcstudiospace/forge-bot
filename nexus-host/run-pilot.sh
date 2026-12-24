#!/bin/bash
# Forge x ICP W2 — Cognitive Nexus pilot bring-up, one clean pass.
# Idempotent by construction: wipes the pilot DB and rebuilds it.
set -u
H=$HOME/src/repos/anda-db/target/release/forge-nexus-host
D=$HOME/forge-icp-nexus/db
K=$HOME/src/repos/Forge/nexus-host/kip
LOG=$HOME/forge-icp-stage/pilot-run.log
exec > >(tee "$LOG") 2>&1

echo "=== wipe + bootstrap ==="
rm -rf "$D"; mkdir -p "$D"
$H bootstrap --db "$D"; echo "BOOTSTRAP_EXIT=$?"

echo "=== actor concepts ==="
for a in forge cosmo ove; do $H probe --db "$D" --as system --file "$K/actor-$a.kip" | head -3; done

echo "=== bindings (class=self, assurance=verified) ==="
$H bind --db "$D" --principal forge --actor C-1; echo "BIND_EXIT=$?"
$H bind --db "$D" --principal cosmo --actor C-2; echo "BIND_EXIT=$?"
$H bind --db "$D" --principal ove   --actor C-3; echo "BIND_EXIT=$?"

echo "=== taxonomy classes ==="
$H probe --db "$D" --as system --file "$K/classes.kip" | head -3

echo "=== draft predicates ==="
for p in must-satisfy classified-as has-gate-state runs-on lacks-capability; do
  $H probe --db "$D" --as system --file "$K/def-$p.kip" | head -3
done

echo "=== seed assertions (as forge) ==="
for i in 1 2 3 4; do
  case $i in
    1) f=seed-1-canonical-order;; 2) f=seed-2-branch-protection;;
    3) f=seed-3-avx2;; 4) f=seed-4-review-runners;;
  esac
  echo "-- $f --"
  $H probe --db "$D" --as forge --file "$K/$f.kip" --params "$K/seed-$i.params.json" | head -6
done
echo "=== PILOT RUN DONE ==="
