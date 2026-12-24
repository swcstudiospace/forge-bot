# Plan 03-01 summary

**An Asterinas guest boots under Kata on the target server and runs shell, Git and Python. One limit: it cannot create a named pipe in the folder the host shares with it.**

Run on the Forge server (2x Xeon E5-2697 v2, no AVX2, KVM), 24 December 2026 (Sydney), with:

```sh
spikes/asterinas-guest/run.sh WORK_DIR
```

Release `3.28.0-20261222-asterinas` of `asterinas/kata-containers` (Kata 3.28.0, Asterinas 0.19.0), its Linux kernel (6.18.15) as the control, and QEMU 10.2.1 and containerd 2.2.2 in the harness container.

| Check | Asterinas | Linux |
|---|---|---|
| Two guests started, running at once | Passes | Passes |
| Start time, each, over three runs | 3.1 to 3.6 s | 1.2 to 2.5 s |
| Exec: shell, Git, Python | Passes | Passes |
| Executor tests, work tree in guest memory | 23 of 23 | 23 of 23 |
| Executor tests, work tree in the shared folder | 22 of 23 | 23 of 23 |
| Stop leaves no VM, shim, task or container | Passes | Passes |

## The limit

`mkfifo` in the shared (virtio-fs) folder fails with "Not a directory". Asterinas 0.19.0's virtio-fs does not implement `mknod`, and the default answers `ENOTDIR`. It works on the guest's `tmpfs`. The one failing test creates such a pipe. A tool that makes named pipes or sockets in the work tree would fail the same way (not tried for sockets). Phase 10 has to choose: keep the work tree on a disk the guest owns, use the Linux guest kernel, or fix it upstream.

## What the run does not show

- Kata ran inside a privileged container on the server, not installed on the host. Docker's and Nomad's use of the Kata runtime is untried (Phase 10).
- No guest had a network.
- The executor was driven by its own tests inside the guest, not by the host over vsock.
- The test skips the Go formatting check, which needs the sources.

## Found on the way

- Booted by plain QEMU, Asterinas 0.19.0 needs a virtio console (`console=hvc0`). With only a serial port it prints nothing and looks hung.
- The container needs a large `/dev/shm`, since Kata backs guest memory with a file there: with Docker's 64 MB default, KVM fails with "Bad address".
- The Kata shim needs a syslog listener, or no guest starts.
- The release's default configuration names the host's `virtiofsd`; the harness uses the one in the bundle.
