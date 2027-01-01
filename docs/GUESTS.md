# A guest for each session

Each session's tools run in a machine of its own: a Kata guest, scheduled by a single-node Nomad on the host's server (SPEC sections 11 and 15). This page is what Phase 10 built: `deploy/guests/`, the host's `Wanda.Guests`, and the executor's flags for it.

## The parts

| Part | What it is |
|---|---|
| `deploy/guests/wanda-guest.nomad.hcl` | The one job: a parameterized batch job, dispatched once for a session |
| `deploy/guests/Dockerfile` | The guest image: Alpine with `sh`, Git, Python, Node, make, gcc and the executor: base images pinned by digest, the tools to a minor version (Node and npm to a major one) |
| `deploy/guests/nomad.hcl`, `wanda-nomad.service` | Nomad, server and client in one, on 127.0.0.1 only, with access control and TLS on |
| `deploy/guests/host-policy.hcl` | What the host's token can do |
| `deploy/guests/install.sh` | Puts all of it on a server, and takes it out again |

## What a guest is

The job fixes it, and the host cannot change it:

- **No network.** `network_mode = "none"`: a guest has its loopback interface and nothing else. Nothing grants a network yet.
- **A machine of its own.** The Docker runtime is `kata-asterinas` or `kata-linux`, and Nomad is set to allow only those two.
- **Little power inside.** Every capability is dropped, no process may gain privileges, and there are at most 1,024 processes (the Asterinas kernel does not yet enforce that number).
- **A fixed image.** The root filesystem is read-only, so a session cannot replace what the next attachment starts. A session writes to its work tree and to `/tmp`, which is in memory and runs no programs (`noexec`).
- **One virtual CPU.** The job sets no hard CPU limit, so the machine keeps Kata's one virtual CPU: a busy or forking session takes no more of the server's processors for what it runs, whatever its guest kernel enforces.
- **A fixed size.** 2,000 MHz and 2 GiB are set aside for it; the virtual machine is sized once, as it starts, at 512 MB and the 2 GiB. The Asterinas kernel fails a write to `memory.max`, so a guest with a memory limit does not start on it: the `kata-asterinas` shim takes the limit out of the container's description, and the machine's size alone is the limit. That size is set at install, so a change to the job's memory is a change to `guest_memory` in `install.sh` too.
- **One work tree,** the allocation's shared folder, at `/alloc/data`. It is not the next guest's: a guest that is lost is not made again in its place. All work trees share one filesystem of a fixed size, apart from the machine's: 100 GB in `/data/wanda-guests` where there is a `/data`, unless `WANDA_WORK_SIZE` and `WANDA_WORK_DIR` say otherwise at install.

Its first process is `wanda-executor --hold`, which only keeps the guest up. Under Kata the guest's one container has no process numbering of its own: process 1 is Kata's agent, not the holder. So the executor knows the guest by its control group, whose lowest numbered process is the holder.

## The connector's guest

The Claude connector runs its `work` tools in a guest of its own ([connector/README.md](../connector/README.md)). `connector/deploy/guest.sh` sets it up on top of this install:

- A Nomad host volume for the connector's work tree, declared in `/etc/nomad.d/wanda-connector.hcl`. Nomad reads the whole folder.
- One job, `wanda-connector`, in its own namespace of the same name (`connector/deploy/wanda-connector-guest.nomad.hcl`). It is like the job of a session's guest, but it mounts the tree at `/work` and runs as the tree's owner.
- A token and a client certificate for the bridge. The token reaches that namespace only, so the bridge cannot touch a session's guest.

`Wanda.Guests.discard/2` empties a guest's own tree, `/alloc/data`, and never a mounted one such as `/work`.

## How the host uses it

`Wanda.Executor.Guest` takes `guests:` with the name of a `Wanda.Guests`, and then gives each session's calls that session's guest:

```elixir
{Wanda.Guests,
 name: Wanda.Guests,
 kernel: "asterinas",
 cli: "/usr/local/bin/nomad",
 nomad: [token: token, cacert: cacert, cert: cert, key: key]}
```

The token and the three files are what `/etc/wanda/guests.env` names.

The guest kernel is that one word: `asterinas` or `linux`. A guest keeps the kernel it was made with, so a change applies to guests made after it.

One `Wanda.Guests` of one host drives the namespace: each attachment ends the others to the same guest, and only one pool can see to it that there is one. A guest that has no room yet stays the session's, and runs once there is room.

A guest is made when its session first needs a tool. Nomad knows it by a hash of the session's id, so a host that restarts finds it again. The executor in it is started with `nomad alloc exec`, whose input and output carry the [executor protocol](EXECUTOR.md): the guest needs no network and no port for this. The token for that start is the first frame.

`nomad alloc exec` does not end the program when the caller is killed. So every start runs with `--sole`, which first ends every other process in the guest but the holder: what a lost attachment left, and its jobs, go. As the protocol already says, jobs end when their executor does.

`Wanda.Guests.discard/2` ends the executor, empties the work tree with `--sole --wipe`, and ends the guest with `--sole --end`, which stops the holder. It does not ask Nomad to stop anything: stopping an allocation makes Nomad start another, and stopping a job takes a permission that could also change what a guest is.

A guest that has ended on its own has nothing left to run that in, so `discard` does nothing for it. Nomad removes its work tree when it collects the ended job, which it is set to do after 10 minutes.

`--sole` refuses to run unless the caller is at the root of its control group namespace and the group's first process is `wanda-executor --hold`, so it does nothing but fail outside a guest.

## Access

The host's token can list and read jobs in the namespace `wanda`, dispatch the guest job and run commands in its guests. It cannot register or stop a job, so it cannot change what a guest is, and it reads no other namespace. It can do anything inside any guest, emptying and ending included: the host is what every session's work passes through, and the isolation is of sessions from each other, not from the host. The install writes it to `/etc/wanda/guests.env`, readable by the account that runs the host and not by its group. The management token stays with root.

So whatever runs as that account can reach every guest. A `Wanda.Guest` executor on the host itself, which is [not a sandbox](EXECUTOR.md), runs as it: do not use one on a server that has sessions in guests.

Nomad's API speaks TLS on 127.0.0.1 and asks every caller for a certificate that the install's own authority signed. So another process on the server can neither take Nomad's first token nor, by listening on its port while it is down, be handed the host's: `Wanda.Nomad` sends the token only to a server with a certificate of that authority. The host's account reads the client certificate's key, which the install gives it only after Nomad's first token is taken, and the token; anyone who can read both can run commands in every guest. The certificates last 825 days and the authority ten years; running the install again renews a certificate within 90 days of its end.

## Installing

On the server, from a checkout:

```sh
sudo deploy/guests/install.sh
```

It makes the filesystem for the work trees, installs Nomad 2.1.1 and the Kata release `3.28.0-20261222-asterinas`, each checked against a pinned digest, adds two Docker runtimes and reloads Docker without restarting it, builds the guest image under a tag that names its contents (so a later install does not change what an existing guest restarts with), starts Nomad, and ends by starting one guest of each kernel. Its log is `/var/log/wanda-guests-install.log`. It needs Docker, KVM and `qemu-system-x86`, and refuses a server where Nomad or Kata are already set up. `--uninstall` takes it out again, Nomad's state, the guest images, the downloads and the log included, and keeps the file that holds the work trees. It refuses while the connector's guest is set up. The layers of the image build stay in Docker's build cache, which is Docker's to clear (`docker builder prune`).

Then, from the account that runs the host, try it with both kernels:

```sh
bazel test //host:guests_live_test --test_output=streamed
```

## Limits

- **What has run with Kata.** `guests_live_test` passes through Nomad with both the Linux and the Asterinas kernel.
- **Named pipes.** An Asterinas guest cannot make one in the work tree ([Phase 3](../.planning/phases/03-asterinas-guest-boot/03-01-SUMMARY.md)). Use the Linux kernel where a tool needs them.
- **Disk.** The work trees have a filesystem of their own, but one guest can fill it for all.
- **Ending guests.** A guest lasts until it is discarded. Nothing discards it yet when a session ends.
- **Snapshots** of a work tree are not built.
