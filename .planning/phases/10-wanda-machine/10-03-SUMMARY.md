# Plan 10-03 summary

**Complete. On the server, 27 December 2026 (Sydney), a command sent to the connector's MCP endpoint ran in a Kata guest that had the work tree at `/work`.**

## What was run

`connector/deploy/install.sh --access work`, the real installer, with nginx's and Let's Encrypt's folders laid over in a mount namespace, so that nothing was exposed. The calls signed in as Claude does (OAuth, then the owner's password and code) and reached the front on 127.0.0.1.

| Check | Result |
|---|---|
| `uname -r` in `shell` | Linux 6.18.15, the guest's; the server runs 7.0.0 |
| User and files | The tree's owner; files made in the guest are the owner's on the server |
| Network and the server | `lo` only; no `/etc/wanda`, empty `/home`; vsock to the host refused |
| Tools | Git, Python 3.12, Node 22 with npm, make, gcc; a program built in the guest |
| `read`, `write`, `job_start`, `job_wait` | Work in the guest |
| `--access read` while the guest ran | Guest, namespace, volume and credentials gone; no `shell` |
| Work tree deleted, Nomad restarted | Nomad did not start; `guest.sh --remove` recovered it |
| `--uninstall --purge` while the guest ran | Nothing of the connector's left, no guest container |
| `guests_live_test` on the new image | Passed with both kernels |

## Found on the way, and fixed

- Nomad does not start while a host volume's folder is missing, which would have stopped every guest: `guest.sh` takes such a volume out first.
- Nomad refuses to delete a namespace while a purged job's guest is still ending: `guest.sh` waits.
- Restarting Nomad while it removed that guest left its exited container behind: `guest.sh` removes it.

## Known limit

`/tmp` in a guest, the connector's and a session's, is mounted `noexec`: programs are built and run in the work tree.
