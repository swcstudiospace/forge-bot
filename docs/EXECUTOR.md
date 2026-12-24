# The executor protocol, version 1

How the host and the program that runs a session's tools talk. The design is in [SPEC.md](SPEC.md) section 11; this page is what Phase 7 built: `guest/` (Go, linked statically, no dependency outside its standard library) and the host's `Forge.Guest`.

## Where it runs

The executor serves one work tree: `forge-executor --root DIR`, with the token in `FORGE_EXECUTOR_TOKEN`. In this phase the host starts it as a child process. **That is a stand-in, not a sandbox.** File requests cannot leave the tree, but a command can do whatever the host's user can, the journals included. Run nothing in it that you would not run yourself. The containment is the guest machine of Phase 10.

## Frames

A frame is a 4-byte big-endian length and then one JSON object, on the executor's standard input and output (Erlang's `packet: 4`). A frame from the host is at most 8 MiB. Binary data is base64 in fields named `data_b64`.

The first frame from the host is `{"type":"hello","v":1,"token":...}`, answered by `{"type":"hello","v":1}`. A wrong version or token is answered `{"type":"error","reason":"version"}` or `"token"`, and the executor ends. The token is made for one start.

## Requests

`{"id":...,"op":...}` and the fields of the op. An id is 1 to 128 bytes and names one request at a time. A field that the op does not name is refused.

Every request gets exactly one final frame: `{"id","type":"final","ok":true,"result":{...}}`, or `"ok":false` with `"error":{"code","message"}`. 32 requests run at once and up to 256 are held; the others wait their turn, and past that a request is answered `busy`. `kill` is always answered. A kill ends a command, and a `read` or a `write` that has not yet replaced its file. A request killed this way, or while it waits, is answered with the error `killed`; a command that was running is answered with its result.

A frame that is not an object with an id, a frame over the limit, or an id that is in use ends the executor, which first kills what it runs. It does the same when its input ends.

| `op` | Fields | Result |
|---|---|---|
| `exec` | `argv`, and optionally `cwd`, `env`, `timeout_ms` (120,000; at most an hour), `max_output_bytes` (1 MiB; at most 4) for each stream | `exit_code` (-1 after a signal), `signal`, `timed_out`, `killed`, `stdout_truncated`, `stderr_truncated` |
| `kill` | `target`, the id of a running request | `killed`: whether it was running |
| `read` | `path`, and optionally `offset`, `limit` (256 KiB; at most 1 MiB) | `data_b64`, `size` and `hash` of the whole file, `eof` |
| `write` | `path`, `data_b64` (at most 4 MiB), `expect_hash` | `hash`, `size` |
| `stat` | `path` | `kind` (`file`, `directory`, `link`, `other`), `size`, `mode` |
| `list` | `path`, and optionally `limit` (1,000; at most 10,000) | `entries`, each with `name`, `kind`, `size`, `mode`; `truncated` |

Error codes: `bad_request`, `busy`, `conflict`, `exec_failed`, `internal`, `killed`, `not_a_directory`, `not_a_file`, `not_found`, `outside_tree`, `permission`, `too_large`.

## Commands

While a command runs, its output comes as `{"id","type":"stdout" or "stderr","seq","data_b64"}`, with `seq` counting both streams from 1, and all of it before the final frame. Output past a stream's limit is read and dropped, and the result says so.

A command runs in a session of its own, with `/dev/null` as its input and an environment built for it: `PATH`, `HOME` (the work tree), `LANG`, `TMPDIR` and what `env` adds. Nothing of the host's is passed on. `argv[0]` is looked up in the executor's fixed `PATH`; there is no shell unless `argv` names one. When the command ends, runs out of time or is killed, so is every process that it started: each one in the session, whichever process group it moved to, as the command that `timeout` runs does, and each one that still carries the request's `FORGE_REQUEST` variable, whichever session it moved to, as a daemon does. Where something still holds the output after the command exits, this happens two seconds later. Only a process that both starts a session of its own and clears its environment lives on until the machine goes.

## Files

A path is relative to the work tree and at most 4,096 bytes. It is cleaned by its text first, so `a/../b` is `b`. A path that leads out of the tree, by its text or through a link, is refused. A relative link that stays inside is followed by `read`, `list` and `cwd`; an absolute link is refused wherever it points.

`read` takes regular files of at most 64 MiB. `write` replaces a whole file in one step, and only the file that the caller expects: `expect_hash` is the SHA-256 of the current content in hex, or `absent` to make a new file, with its directories. A file that is replaced keeps its mode. A link is not written through. The new content is written before the check, and the check and the replacement are not one step against a command that writes the same file at that moment.

## The host's tools

`Forge.Executor.Guest` offers the model three tools. `Forge.Executor.Guest.tools/1` declares them to the core; `shell` asks for approval unless the host says otherwise (SPEC section 7). `edit` is allowed; a host that approves commands one by one can make it ask too, since an edit can change what an approved command does.

| Tool | Arguments | What it does |
|---|---|---|
| `read` | `path` | The first 256 KiB of a text file, and whether that is all of it |
| `edit` | `path`, `old`, `new` | Replaces `old`, which must be there exactly once, if the file has not changed since it was read. An empty `old` makes a new file |
| `shell` | `command`, and optionally `cwd`, `timeout_ms` (120,000; at most 600,000) | Runs `/bin/sh -c`; 128 KiB of each stream is kept, and each piece is passed to subscribers as it arrives |

A call that the session cancels has its command killed, and so has one whose task or session dies. Steering does not interrupt a command: the core interrupts only reading tools. A call that runs when the executor dies fails; a supervisor starts `Forge.Guest` again for the calls after it.

## What this does not do

- One `Forge.Guest` serves every session that its host is configured with. A guest for each session, without a network unless granted, is Phase 10.
- `resume`, which replays frames after a dropped connection, comes with a connection that can drop (Phase 10).
- `search`, hashline edits and background jobs are Phase 8.
- Effect classes beyond each tool's own declaration, deny and ask rules and plan mode are Phase 9.
