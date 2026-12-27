# Plan 10-02 summary

**Complete. On the server, 27 December 2026 (Sydney): uninstall, install, uninstall and reinstall, then `guests_live_test` passed with both kernels.**

## What stayed behind, and is fixed

| Left after uninstall | Why | Fix |
|---|---|---|
| The `kata-asterinas` and `kata-linux` runtimes in `docker info` | Docker keeps its runtimes when its file no longer names any | The uninstall writes an empty list, waits for Docker to read it, then takes it out of the file |
| `wanda-nomad.service` among systemd's failed units | Nomad ends with a failure when it is stopped | `systemctl reset-failed` |
| `/etc/kata-containers` and `/run/kata-containers/shared/sandboxes`, empty | Only what was in them was removed | Empty folders are removed |
| An empty `/etc/docker/daemon.json` on a machine that had none | The install made the file for the runtimes | It is removed if the install made it and nothing else is in it |

The last row does not happen on this server, which has its own `daemon.json`; it was checked by running the installer's functions with `docker` and `systemctl` stood in.

## What the last cycle showed

- The two uninstalled states differ only in ports and processes of other work on the server.
- Kept, by design: the file that holds the work trees, `/data/wanda-guests/work.img`. The image build's layers stay in Docker's build cache.
- There before Wanda, and not hers: `/opt/nomad`, the `nomad` account, another project's `forge` files.
- After the reinstall, `bazel test //host:guests_live_test` passed.
