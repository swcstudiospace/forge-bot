#!/usr/bin/env bash
# Origin: wanda
# Phase 3 spike (SPK-02): run Asterinas and Linux guests under Kata on this machine and test them.
#
#   spikes/asterinas-guest/run.sh WORK_DIR
#
# Needs Docker, Bazel, curl and /dev/kvm. Kata runs inside a PRIVILEGED container, which has root
# power over the machine while it runs: use it only where that is acceptable. Nothing is installed
# on the host. Results are written to WORK_DIR/out; the exit status is 1 while any check fails.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=${1:?usage: run.sh WORK_DIR}
release=3.28.0-20261222-asterinas
tarball=kata-static-3.28.0-asterinas-amd64.tar.zst
digest=80fe1712b4dfe5cc7505c683ee299925c28ef4e606d30e5f9a0ff1ddc5058a13

mkdir -p "$work/out" "$work/image"
work=$(cd "$work" && pwd)

verified() { echo "$digest  $work/$tarball" | sha256sum -c --quiet >/dev/null 2>&1; }
if ! verified; then
  curl -fsSL --retry 3 -o "$work/$tarball" \
    "https://github.com/asterinas/kata-containers/releases/download/$release/$tarball"
  verified || {
    echo "the Kata release does not match its pinned digest" >&2; exit 1
  }
fi

# The guest runs Wanda's own executor tests, as a static binary built by the pinned Go SDK.
(cd "$repo/guest" && CGO_ENABLED=0 GOTOOLCHAIN=local \
  bazel run @rules_go//go -- test -c -trimpath -o "$work/image/executor.test" ./executor)
cp "$here/guest.Dockerfile" "$work/image/Dockerfile"
docker build -q -t wanda-spk02-guest:1 "$work/image"
docker save -o "$work/guest.tar" wanda-spk02-guest:1
chmod 644 "$work/guest.tar"
docker build -q -t wanda-spk02-host:1 "$here/host"

# Results left by an earlier run must never pass for this one's.
rm -f "$work/out/results.log"
# --rm also removes the anonymous volume that holds the guests' containerd state.
docker run --rm --name wanda-spk02 --privileged --network none \
  --memory 16g --shm-size 8g --pids-limit 4096 \
  --tmpfs /run -v /var/lib/wanda-kata \
  -e "OWNER=$(id -u):$(id -g)" \
  -v "$work:/spike:ro" -v "$work/out:/out" \
  wanda-spk02-host:1
