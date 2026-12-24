#!/usr/bin/env bash
# Origin: forge
# Container-only set-up that a real host already has, then the test.
set -euo pipefail

# cgroup v2 allows child controllers only when the parent holds no processes.
mkdir -p /sys/fs/cgroup/init
while read -r pid; do
  echo "$pid" >/sys/fs/cgroup/init/cgroup.procs 2>/dev/null || true
done </sys/fs/cgroup/cgroup.procs
sed -e 's/ / +/g' -e 's/^/+/' </sys/fs/cgroup/cgroup.controllers >/sys/fs/cgroup/cgroup.subtree_control

# The Kata shim logs to syslog, and no guest starts without a listener.
busybox syslogd -n -O /out/syslog.log &
sleep 1

status=0
/spk02/kata-test.sh || status=$?
chown -R "${OWNER:?}" /out
exit "$status"
