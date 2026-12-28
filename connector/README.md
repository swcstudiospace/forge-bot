# Wanda connector for Claude

Gives Claude Wanda's tools: reading, searching and editing files in one work tree on your server, and, if you allow it, running commands on them in a guest machine. Claude does the thinking; Wanda does the work, under her own rules.

```
Claude ── HTTPS, OAuth ──> nginx ──> wanda-connector (sign-in and MCP, its own user)
                                          │ Unix socket
                                          v
                                     wanda-bridge (your user; network to this machine's Nomad at most)
                                     Wanda.Host: journal, core policy, executor, task inbox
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

There are also `wanda_status` and the [task tools](#tasks). The other tools are the ones Wanda declares, so a tool she gains later shows up without a change here.

With `work`, every tool runs in a guest ([docs/GUESTS.md](../docs/GUESTS.md)): a Kata virtual machine that sees the work tree at `/work` and nothing else of the server, has no network, and runs as the tree's owner. It has `sh`, Git, Python 3, Node 22 with npm, make and gcc. It keeps running between calls. With `read` and `edit`, the tools run on the server, as your user, in a fence: an empty file system lies over `/run` and every home folder, and they have no network.

Calls run one at a time, each as one turn of one Wanda session, so:

- the core's policy decides it, and it is in the journal before it runs;
- a call without a `call_id` runs only while its caller waits, and no call runs after a cancel, a restart, or too long behind other calls; one that was cut is reported as possibly having had effects;
- `edit` changes only lines that `read` or `search` showed, of the file as it was shown;
- a command or a wait ends within four minutes of the call; use `job_start` for longer work;
- a large `read`, `search` or `list` gives fewer lines rather than cut ones, and the middle of a long command output is cut.

A session is left for a new one before its journal is full. Claude is told, and reads files again; jobs go on and can still be read and ended. The four newest journals are kept.

## Call ids

Each tool Wanda declares also takes an optional `call_id`: 1 to 60 letters, digits, `_` or `-`, chosen by the client, a new one for each new call. A call that has one is run once. If the connection drops, the call goes on (only an explicit cancel stops it), and sending the same `call_id` with the same tool and arguments again gives its result instead of running it a second time, also after a restart, for as long as its journal is kept. A call that was refused before it reached Wanda, as when too many wait, may be sent again. The same `call_id` for another call, or another task, is refused.

## Approvals

A call that the policy marks `ask` (see [Narrow single tools](#narrow-single-tools)) waits for you at `https://wanda.example.com/approvals`. Sign in there with the owner password and an authenticator code, read the arguments, and approve or deny. If you do not answer within about four minutes of the call, it is not run. The wait comes out of the call's time, so a command that you approve late has that much less of it; `job_start` is for long work. Calls run one at a time, so the ones behind it wait too.

## Tasks

KanbanOS, the Space, or anything else that holds the task token can leave work for Claude:

```sh
# TASK_TOKEN holds the task token. Through a file, it is on no command line.
curl -sS https://wanda.example.com/tasks \
  -H @<(printf 'Authorization: Bearer %s\n' "$TASK_TOKEN") \
  -H 'Content-Type: application/json' \
  -d '{"title": "Fix the README", "instructions": "The install steps are out of date.", "source": "kanbanos"}'
```

The answer is the task, with its `id`. `GET /tasks/<id>` gives its `status` (`queued`, `taken`, `done` or `failed`) and, once Claude has reported, the `report`; `GET /tasks` lists the tasks. The token does only this: it cannot call a tool or approve a call.

Claude has three tools for the inbox, at any `--access`:

- `wanda_tasks` lists the tasks;
- `wanda_task_take` takes one and gives its instructions;
- `wanda_task_report` says it is `done` or `failed`, with a report.

A tool call that names a taken task in `task` goes into that task's own journal. At most 100 tasks can be open, and the 100 newest finished ones are kept.

## What it does not protect

- Claude can read every file in the work tree, `.env` files included.
- In `work` access, Wanda does not ask before a command unless [your policy](#narrow-single-tools) says `ask`. Otherwise what asks is Claude's own permission setting for the tool, so leave those tools on "Needs approval" unless you mean otherwise.
- Commands run in the guest. They can read and write the work tree and the guest's `/tmp`, and reach no network and nothing else of the server. No program runs from `/tmp` (it is mounted `noexec`), so build and run programs in the tree.
- What a tool writes in the work tree can run later, outside the guest, such as a build script. `edit` and `write` leave `.git` folders alone, so they cannot set up a Git hook; commands can.

## Install

You need systemd 257 or later, a DNS name that points straight at the server (not through a proxy), nginx with certbot, Node 22, the Rattle compiler for the pinned commit, and `qemu-x86_64` on a processor without AVX2.

For `--access work`, install Wanda's guests on the server first, from a checkout (they need KVM and Docker; [docs/GUESTS.md](../docs/GUESTS.md)):

```sh
sudo deploy/guests/install.sh
```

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

`--allow-from` copies the `allow` lines of a site of yours, so that only [Anthropic's addresses](https://platform.claude.com/docs/en/api/ip-addresses) reach the connector; the sign-in page is open to your browser. Where certbot has no account yet, add `--agree-tos --email ADDRESS`. With `--access work`, the guest has the Linux kernel unless `--kernel asterinas` says otherwise (which cannot make named pipes in the tree, [docs/GUESTS.md](../docs/GUESTS.md)).

The first run prints the connector URL, the OAuth client ID and secret, an owner password, an authenticator secret and the [task token](#tasks), once. Save them in your password manager.

In Claude, open **Settings > Connectors > Add custom connector**. Enter the URL, and under **Advanced settings** the client ID and secret. Sign in with the owner password and the authenticator code.

## Narrow single tools

Put rules in `/etc/wanda-bridge/policy.json` (root's own) and run the install again:

```json
{"tools": {"shell": "ask", "job_start": "deny"}}
```

`deny` refuses the tool. `ask` holds each call until you [approve it](#approvals). A policy that cannot be read denies every tool.

## Look, update, remove

```sh
systemctl status wanda-bridge wanda-connector
journalctl -u wanda-bridge -u wanda-connector -n 100
sudo ~/wanda-connector-dist/deploy/install.sh --uninstall          # keeps secrets and sessions
sudo ~/wanda-connector-dist/deploy/install.sh --uninstall --purge
```

To update, pull in that clone, build and install again: the secrets stay, and an install that has no task token yet gets one, printed once. The guest keeps the image of the connector's last install, so after `deploy/guests/install.sh` brings a new one, install the connector again. Take the connector out before the guests: `deploy/guests/install.sh --uninstall` refuses while the connector uses them. If the clone is the folder that the tools work in, moving to `edit` or `work` needs a second clone elsewhere to build from. If you give `--access` more than it had, Claude must sign in again, since each sign-in holds only for what its page showed. To change the sign-in secrets and the task token, delete `/etc/wanda-connector/front.env` and install again.

## Tests

`bazel test //connector/...` runs the bridge through the real core and guest executor, with a stand-in Nomad for `work`'s guest, and runs the packed release over its socket. `npm test` in this folder runs the front.
