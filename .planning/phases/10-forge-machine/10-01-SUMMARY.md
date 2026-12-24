# Plan 10-01 summary

**Built, then run with Kata on the server. The first install failed at its last step; what it found is fixed below. The Asterinas guest through Nomad is left to the next install.**

## What was tried

On the Forge server, 24 December 2026 (Sydney), Nomad 2.1.1 run as an ordinary user with the repository's configuration, the job dispatched with `runc` in place of the Kata runtimes, and the host driving it:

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

## What the first run did not show

- Docker's and Nomad's use of the Kata runtime, with either guest kernel (criterion 2 rests on the kernel's name reaching the job).
- The install script as a whole; its last step, a guest of each kernel, was tried with `runc`.
