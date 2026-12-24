#!/usr/bin/env bash
# Origin: wanda
# Runs as root inside the container from run.sh. Installs the Kata release to /opt/kata, starts its
# own containerd, and for each guest kernel: starts two guests, runs shell, Git, Python and the
# executor tests in them, and stops them.
set -euo pipefail

tarball=/spike/kata-static-3.28.0-asterinas-amd64.tar.zst
image=docker.io/library/wanda-spk02-guest:1
log=/out/results.log
lib=/var/lib/wanda-kata
sock=/run/wanda-kata/containerd.sock
guests=(wanda-a wanda-b)
failed=0

: >"$log"
say() { echo "$*" | tee -a "$log"; }
record() { # record STATUS TEXT
  if [[ $1 -eq 0 ]]; then
    say "RESULT ok: $2"
  else
    say "RESULT FAIL($1): $2"
    failed=1
  fi
}
ctr_() { timeout 180 ctr -a "$sock" "$@"; }

tar --zstd --no-same-owner -xf "$tarball" -C / ./opt/kata
say "RESULT installed: $(/opt/kata/bin/kata-runtime --version | head -n 1)"

mkdir -p /run/wanda-kata "$lib/etc"
for kernel in asterinas qemu; do
  # The release names the host's virtiofsd; use the one it ships.
  sed -e 's#^virtio_fs_daemon = .*#virtio_fs_daemon = "/opt/kata/libexec/virtiofsd"#' \
    -e 's#^valid_virtio_fs_daemon_paths = .*#valid_virtio_fs_daemon_paths = ["/opt/kata/libexec/virtiofsd"]#' \
    "/opt/kata/share/defaults/kata-containers/configuration-$kernel.toml" >"$lib/etc/$kernel.toml"
done
cat >"$lib/etc/containerd.toml" <<CONFIG
version = 3
root = "$lib/root"
state = "/run/wanda-kata/state"
disabled_plugins = ["io.containerd.grpc.v1.cri", "io.containerd.cri.v1.images", "io.containerd.cri.v1.runtime"]
[grpc]
  address = "$sock"
[ttrpc]
  address = "$sock.ttrpc"
CONFIG
PATH=/opt/kata/bin:$PATH containerd --config "$lib/etc/containerd.toml" >/out/containerd.log 2>&1 &
ready=0
for _ in $(seq 50); do
  if ctr_ version >/dev/null 2>&1; then
    ready=1; break
  fi
  sleep 0.2
done
if [[ $ready -eq 0 ]]; then
  record 1 "containerd did not come up after 50 tries"
  exit "$failed"
fi
ctr_ images import /spike/guest.tar >/dev/null

qemus() { pgrep -fc 'qemu.*sandbox-wanda-' || true; }
shims() { pgrep -fc 'containerd-shim-kata-v2 .*-id wanda-' || true; }
remove() {
  ctr_ task kill -s SIGKILL "$1" >/dev/null 2>&1 || true
  sleep 1
  ctr_ task delete -f "$1" >/dev/null 2>&1 || true
  ctr_ container delete "$1" >/dev/null 2>&1 || true
}
check() { # check LABEL GUEST SCRIPT
  local out status=0
  out=$(ctr_ task exec --exec-id "x$RANDOM$RANDOM" "$2" sh -c "$3" 2>&1) || status=$?
  record "$status" "$1: $(printf '%s' "$out" | tail -n 4 | tr '\n' ' ' | cut -c1-300)"
}

nothing_left() { # nothing_left WHAT COUNT
  record "$([[ $2 -eq 0 ]] && echo 0 || echo 1)" "$1 left after stop: $2"
}

# The guest's shell expands these, not this one.
# shellcheck disable=SC2016
executor_tests='cd /tmp && TMPDIR=$1 /executor.test -test.count=1 -test.v -test.skip Formatted -test.timeout=120s >/tmp/exec.log 2>&1
status=$?
echo "pass=$(grep -c -e "--- PASS" /tmp/exec.log) fail=$(grep -c -e "--- FAIL" /tmp/exec.log)"
grep -A1 -e "--- FAIL" /tmp/exec.log | head -n 3
exit $status'

for kernel in asterinas qemu; do
  name=$kernel
  [[ $kernel == qemu ]] && name=linux
  say "== guest kernel: $name"
  started=()
  for id in "${guests[@]}"; do
    since=$(date +%s%N)
    status=0
    ctr_ run -d --runtime io.containerd.kata.v2 --runtime-config-path "$lib/etc/$kernel.toml" \
      "$image" "$id" sleep 900 >>"$log" 2>&1 || status=$?
    record "$status" "start $id: $((($(date +%s%N) - since) / 1000000)) ms"
    if [[ $status -eq 0 ]]; then started+=("$id"); else remove "$id"; fi
  done
  # The same counts must reach zero after the stop, so they are checked while they cannot be.
  running=$(qemus)
  record "$([[ $running -eq ${#guests[@]} ]] && echo 0 || echo 1)" "guests running at once: $running"
  running=$(shims)
  record "$([[ $running -eq ${#guests[@]} ]] && echo 0 || echo 1)" "Kata shims running: $running"

  for id in "${started[@]}"; do
    check "kernel in $id" "$id" 'uname -srm'
    check "shell in $id" "$id" 'echo a | tr a b'
    check "git in $id" "$id" 'cd /tmp && git init -q g && cd g && echo hi >f && git add f &&
      git -c user.name=t -c user.email=t@t commit -qm x && git log --oneline | wc -l'
    check "python in $id" "$id" 'python3 -c "import subprocess, sys
print(sys.version.split()[0], subprocess.check_output([\"git\", \"--version\"], text=True).strip())"'
  done
  if [[ ${#started[@]} -gt 0 ]]; then
    id=${started[0]}
    check "named pipe on the shared folder" "$id" 'mkfifo /tmp/p && rm /tmp/p'
    check "named pipe in memory" "$id" 'mkfifo /dev/shm/p && rm /dev/shm/p'
    # The tests make their work trees under TMPDIR: on the shared folder, then in memory.
    for dir in /tmp /dev/shm; do
      check "executor tests in $dir" "$id" "set -- $dir
$executor_tests"
    done
  fi

  for id in "${guests[@]}"; do remove "$id"; done
  sleep 2
  # A clean stop leaves no VM, no shim and no record in containerd.
  nothing_left "guest VMs" "$(qemus)"
  nothing_left "Kata shims" "$(shims)"
  nothing_left "tasks" "$(ctr_ task list -q | wc -l)"
  nothing_left "containers" "$(ctr_ container list -q | wc -l)"
done

exit "$failed"
