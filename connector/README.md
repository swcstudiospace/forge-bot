# Wanda connector for Claude

Gives Claude Wanda's tools: reading, searching and editing files in one work tree on your server, and, if you allow it, running commands on them in a guest machine. Claude does the thinking; Wanda does the work, under her own rules.

```
Claude ── HTTPS, OAuth ──> nginx ──> wanda-connector (sign-in and MCP, its own user)
                                          │ Unix socket
                                          v
                                     wanda-bridge (your user; network to this machine's Nomad at most)
                                     Wanda.Host: journal, core policy, executor
                                          │ with --access work
                                          v
                                     a Kata guest: the work tree at /work, no network
```

This is the "Claude drives" side of [SPEC section 13.3](../docs/SPEC.md): Wanda serves tools, and the turn loop is the model's.

## What Claude gets

| `--access` | Tools |
|---|---|
| `read` | `read`, `list`, `search` |
| `edit` | those, and `edit`, `write` |
| `work` | those, and `shell`, `job_start`, `job_poll`, `job_wait`, `job_kill` |

There is also `wanda_status`. The tools are the ones Wanda declares, so a tool she gains later shows up without a change here.

With `work`, every tool runs in a guest ([docs/GUESTS.md](../docs/GUESTS.md)): a Kata virtual machine that sees the work tree at `/work` and nothing else of the server, has no network, and runs as the tree's owner. It has `sh`, Git, Python 3, Node 22 with npm, make and gcc. It keeps running between calls. With `read` and `edit`, the tools run on the server, as your user, in a fence: an empty file system lies over `/run` and every home folder, and they have no network.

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
- Commands run in the guest. They can read and write the work tree and the guest's `/tmp`, and reach no network and nothing else of the server. No program runs from `/tmp` (it is mounted `noexec`), so build and run programs in the tree.
- What a tool writes in the work tree can run later, outside the guest, such as a build script. `edit` and `write` leave `.git` folders alone, so they cannot set up a Git hook; commands can.

## Install

You need systemd 257 or later, a DNS name that points straight at the server (not through a proxy), nginx with certbot, Node 22, the Rattle compiler for the pinned commit, and `qemu-x86_64` on a processor without AVX2.

For `--access work`, install Wanda's guests on the server first, from a checkout (they need KVM and Docker; [docs/GUESTS.md](../docs/GUESTS.md)):

```sh
sudo deploy/guests/install.sh
```

As yourself, from a clone that is **not** inside the folder that the tools will work in. What you build there is installed as root, so no tool may be able to change it; the install refuses a tree that overlaps the clone or the built folder.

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

`--allow-from` copies the `allow` lines of a site of yours, so that only [Anthropic's addresses](https://platform.claude.com/docs/en/api/ip-addresses) reach the connector; the sign-in page is open to your browser. Where certbot has no account yet, add `--agree-tos --email ADDRESS`. With `--access work`, the guest has the Linux kernel unless `--kernel asterinas` says otherwise (which cannot make named pipes in the tree, [docs/GUESTS.md](../docs/GUESTS.md)).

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

To update, pull in that clone, build and install again: the secrets stay. The guest keeps the image of the connector's last install, so after `deploy/guests/install.sh` brings a new one, install the connector again. Take the connector out before the guests: `deploy/guests/install.sh --uninstall` refuses while the connector uses them. If you give `--access` more than it had, Claude must sign in again, since each sign-in holds only for what its page showed. To change the sign-in secrets, delete `/etc/wanda-connector/front.env` and install again.

## Tests

`bazel test //connector/...` runs the bridge through the real core and guest executor, with a stand-in Nomad for `work`'s guest, and runs the packed release over its socket. `npm test` in this folder runs the front.
