# Plan 10-01 summary

**Built and tried on Nomad with Docker's ordinary runtime. Not yet run with Kata: that waits on the install, which needs root.**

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

## What the run does not show

- Docker's and Nomad's use of the Kata runtime, with either guest kernel (criterion 2 rests on the kernel's name reaching the job).
- The install script as a whole; its last step, a guest of each kernel, was tried with `runc`.
