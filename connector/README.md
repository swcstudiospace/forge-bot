# Wanda connector for Claude

Gives Claude Wanda's tools: reading, searching and editing files in one work tree on your server, and, if you allow it, running commands there. Claude does the thinking; Wanda does the work, under her own rules.

```
Claude ── HTTPS, OAuth ──> nginx ──> wanda-connector (sign-in and MCP, its own user)
                                          │ Unix socket
                                          v
                                     wanda-bridge (your user, no network)
                                     Wanda.Host: journal, core policy, guest executor
```

This is the "Claude drives" side of [SPEC section 13.3](../docs/SPEC.md): Wanda serves tools, and the turn loop is the model's.

## What Claude gets

| `--access` | Tools |
|---|---|
| `read` | `read`, `list`, `search` |
| `edit` | those, and `edit`, `write` |
| `work` | those, and `shell`, `job_start`, `job_poll`, `job_wait`, `job_kill` |

There is also `wanda_status`. The tools are the ones Wanda declares, so a tool she gains later shows up without a change here.

Calls run one at a time, each as one turn of one Wanda session, so:

- the core's policy decides it, and it is in the journal before it runs;
- a call runs only while its caller waits: after a restart, a cancel, or too long behind other calls it is not run, and one that was cut is reported as possibly having had effects;
- `edit` changes only lines that `read` or `search` showed, of the file as it was shown;
- a command or a wait ends within four minutes of the call; use `job_start` for longer work;
- a large `read`, `search` or `list` gives fewer lines rather than cut ones, and the middle of a long command output is cut.

A session is left for a new one before its journal is full. Claude is told, and reads files again; jobs go on and can still be read and ended. The four newest journals are kept.

## What it does not protect

- Claude can read every file in the work tree, `.env` files included.
- In `work` access, Wanda does not ask before a command. What asks is Claude's own permission setting for the tool, so leave those tools on "Needs approval" unless you mean otherwise.
- Commands run on the server itself, as your user, not in a guest machine of their own. Wanda has guests (roadmap phase 10), and the connector does not use them yet. The service lays an empty file system over `/run` and over every home folder, so no socket, key or sign-in there is reachable; it gives commands no network, no `sudo` or Docker, and no view of other processes. Outside the homes they can read what your user can read. That is a fence, not a virtual machine.
- Commands can write the work tree and the bridge's own session files, since they run as the bridge's user. They cannot write the policy, and cannot reach the bridge's socket, which systemd makes and hands to the bridge.
- What a tool writes in the work tree can run later, outside the fence, such as a build script. `edit` and `write` leave `.git` folders alone, so they cannot set up a Git hook; commands can.

## Install

You need systemd 257 or later, a DNS name that points straight at the server (not through a proxy), nginx with certbot, Node 22, the Rattle compiler for the pinned commit, and `qemu-x86_64` on a processor without AVX2.

Build as yourself. What you build is installed as root, so no tool may be able to change it or the clone it comes from:

- With `--access edit` or `work`, the clone and the folder that the tools work in must be apart.
- With `--access read`, where no tool writes and that folder is mounted read-only, the clone may be that folder. Before it turns the connector on, the install checks that the bridge sees that folder as read-only.
- The built folder is always apart from it.

The install refuses anything else. A build takes the clone as it is at that moment, uncommitted files included, so build when nothing else is changing it. If Claude has had `edit` or `work` access to a folder, read what changed there before you ever build from it.

The commands below make a clone of its own; to build in a clone you already have, start at its `main` branch with the toolchain lines.

```sh
git clone https://github.com/swcstudiospace/forge-bot ~/wanda-release && cd ~/wanda-release
toolchain/fetch-rattle.sh
toolchain/use-rattle.sh /path/to/rattle
connector/deploy/build.sh ~/wanda-connector-dist
```

Then:

```sh
sudo ~/wanda-connector-dist/deploy/install.sh \
  --domain wanda.example.com \
  --tree /path/to/your/repositories \
  --access work \
  --allow-from /etc/nginx/sites-available/a-site-that-admits-only-claude
```

`--allow-from` copies the `allow` lines of a site of yours, so that only [Anthropic's addresses](https://platform.claude.com/docs/en/api/ip-addresses) reach the connector; the sign-in page is open to your browser. Add `--network` if commands must reach the network, services of this server's own included. Where certbot has no account yet, add `--agree-tos --email ADDRESS`.

The first run prints the connector URL, the OAuth client ID and secret, an owner password and an authenticator secret, once. Save them in your password manager.

In Claude, open **Settings > Connectors > Add custom connector**. Enter the URL, and under **Advanced settings** the client ID and secret. Sign in with the owner password and the authenticator code.

## Narrow single tools

Put rules in `/etc/wanda-bridge/policy.json` (root's own) and run the install again:

```json
{"tools": {"shell": "deny", "job_start": "deny"}}
```

There is no approver behind the bridge, so `ask` refuses just as `deny` does. A policy that cannot be read denies every tool.

## Look, update, remove

```sh
systemctl status wanda-bridge wanda-connector
journalctl -u wanda-bridge -u wanda-connector -n 100
sudo ~/wanda-connector-dist/deploy/install.sh --uninstall          # keeps secrets and sessions
sudo ~/wanda-connector-dist/deploy/install.sh --uninstall --purge
```

To update, pull in that clone, build and install again: the secrets stay. If the clone is the folder that the tools work in, moving to `edit` or `work` needs a second clone elsewhere to build from. If you give `--access` more than it had, Claude must sign in again, since each sign-in holds only for what its page showed. To change the sign-in secrets, delete `/etc/wanda-connector/front.env` and install again.

## Tests

`bazel test //connector/...` runs the bridge through the real core and guest executor, and runs the packed release over its socket. `npm test` in this folder runs the front.
