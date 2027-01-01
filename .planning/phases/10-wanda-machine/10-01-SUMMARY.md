# Plan 10-01 summary

**Complete. Built, run with Kata on the server, and verified through Nomad with both guest kernels.**

## What was tried

On the Wanda server, 24 December 2026 (Sydney), Nomad 2.1.1 run as an ordinary user with the repository's configuration, the job dispatched with `runc` in place of the Kata runtimes, and the host driving it:

| Check | Result |
|---|---|
| Two sessions: files and processes | Neither sees the other's |
| Network | The loopback interface only |
| Attachment killed without being closed | The next call attaches again; the old jobs are gone, the files remain |
| Host pool restarted | The same guest is found again |
| Discard | Tree emptied, guest ended; a later call gets a new, empty guest |
| The host's token | Cannot register or stop a job |
| Root filesystem | Read-only; only the work tree and `/tmp` can be written |

## Found on the way

- Stopping an allocation makes Nomad start a replacement, whatever the job's reschedule block says. A guest is ended from inside instead.
- `nomad alloc exec` leaves the program running when the caller is killed, and can cut the last of its output as it exits. Each start clears the guest first; the protocol's frames are never cut while the executor runs.
- Git in a guest refuses a work tree that another user owns, so the image names the tree as safe.

## What the first install with Kata found (25 December 2026, Sydney)

- The Asterinas kernel fails a write to `memory.max` with an I/O error, so no guest with a memory limit starts on it, under Docker or Nomad. The install's Docker check gave no limit, so it passed. The `kata-asterinas` shim now takes the limit out, the machine is sized for it, and the Docker check gives the limit.
- A Kata guest's container has no process numbering of its own, with either kernel: process 1 is Kata's agent. `--sole` and `--end` refused to run. They now work from the control group.
- The Asterinas guest has no `/proc/net`; the network check asks `ip`.

`guests_live_test` passes with the Linux kernel through Nomad. The holder and the clearing were also run under Docker with both kernels.

## The second install (24 December 2026, UTC)

`deploy/guests/install.sh` ran end to end, its last step included (a guest of each kernel through Nomad), and `bazel test //host:guests_live_test` passed with both kernels:

| Criterion | Evidence |
|---|---|
| Two sessions cannot see each other's files or processes | The live test, on each kernel |
| Switching the guest kernel is a configuration change | The live test runs the same pool with `kernel: "asterinas"` and `"linux"` |
| A guest has no network unless granted | Only `lo` in each guest |
