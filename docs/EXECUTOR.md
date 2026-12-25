# The executor protocol, version 1

How the host and the program that runs a session's tools talk. The design is in [SPEC.md](SPEC.md) section 11; this page is what Phases 7 and 8 built: `guest/` (Go, linked statically, no dependency outside its standard library) and the host's `Wanda.Guest`.

## Where it runs

The executor serves one work tree: `wanda-executor --root DIR`, with the token in `WANDA_EXECUTOR_TOKEN`. It needs `/proc` mounted and readable, and does not start without it: a command's working directory is named through `/proc/self/fd`, and what a command started is found there. The containment is the machine that it runs in. `Wanda.Guests` starts it in a guest of the session's own ([GUESTS.md](GUESTS.md)). A host given a `Wanda.Guest` instead starts it as a child process on the host. **That is not a sandbox:** file requests cannot leave the tree, but a command can do whatever the host's user can, the journals included. Run nothing in it that you would not run yourself.

In a guest it takes these flags besides:

| Flag | What it does |
|---|---|
| `--token-frame` | The token is the first frame the executor reads, not an environment variable |
| `--sole` | First ends every other process in the guest but the one that holds it |
| `--wipe` | With `--sole`: empties the work tree and ends |
| `--end` | With `--sole`: ends the guest |
| `--hold` | Alone: holds a guest up as its first process |

**Who can read the token.** A token given in `WANDA_EXECUTOR_TOKEN` stays in `/proc/<executor>/environ`, which any command can read, since it runs as the same user; the executor cannot take it out of there. With `--token-frame`, which is how `Wanda.Guest` always gives it, it is in neither the environment nor the arguments, though the same user may still be able to read the executor's memory. Treat it as no secret from the commands. It is checked only in the first frame, and made anew for each start.

## Frames

A frame is a 4-byte big-endian length and then one JSON object, on the executor's standard input and output (Erlang's `packet: 4`). A frame from the host is at most 8 MiB. Binary data is base64 in fields named `data_b64`.

The first frame from the host is `{"type":"hello","v":1,"token":...}`, answered by `{"type":"hello","v":1}`. Fields that the executor does not know are ignored in this frame only. A wrong version or token is answered `{"type":"error","reason":"version"}` or `"token"`, and the executor ends. The token is made for one start.

## Requests

`{"id":...,"op":...}` and the fields of the op. An id is 1 to 128 bytes and names one request at a time. A field that the op does not name is refused, and so is a field name that is not in lower case.

Every request gets exactly one final frame: `{"id","type":"final","ok":true,"result":{...}}`, or `"ok":false` with `"error":{"code","message"}`. 32 requests run at once and up to 256 are held, with at most 64 MiB of request frames between them; the others wait their turn, and past either limit a request is answered `busy`. A `job_wait` only waits, so it takes no place among the 32: 32 of them can wait at once, and one more is answered at once with what there is. `kill` is always answered, and `job_kill` takes no place either. A kill ends a command, a `search`, a `read`, `stat` or `list`, a `write` that has not yet replaced its file, and a `job_wait` (never the job). A request killed this way, or while it waits, is answered with the error `killed`; a command that was running is answered with its result, and a `job_wait` with where the job is.

A frame that does not read as one object with an id, a frame over the limit, or an id that is in use ends the executor, which first kills what it runs. It does the same when its input ends.

| `op` | Fields | Result |
|---|---|---|
| `exec` | `argv`, and optionally `cwd`, `env`, `timeout_ms` (120,000; at most an hour), `max_output_bytes` (1 MiB; at most 4) for each stream | `exit_code` (-1 after a signal), `signal`, `timed_out`, `killed`, `stdout_truncated`, `stderr_truncated` |
| `kill` | `target`, the id of a running request | `killed`: whether it was running |
| `read` | `path`, and optionally `limit` (256 KiB; at most 1 MiB) and either `offset` or `from_line` with `max_lines` | `data_b64`, `size` and `hash` of the whole file, `eof`; by lines also `from_line`, `lines`, `total_lines`, `cut` |
| `write` | `path`, `data_b64` (at most 4 MiB), `expect_hash` | `hash`, `size` |
| `stat` | `path` | `kind` (`file`, `directory`, `link`, `other`), `size`, `mode` |
| `list` | `path`, and optionally `limit` (1,000; at most 10,000) | `entries`, each with `name`, `kind`, `size`, `mode`; `truncated`, `skipped` |
| `search` | `pattern`, and optionally `path`, `glob`, `ignore_case`, `max_matches` (100; at most 1,000) | `files`, each with `path`, `hash`, `total_lines` and `matches` (`line`, `text`, `cut`); `truncated`, `skipped` |
| `job_start` | `argv`, and optionally `cwd`, `env`, `timeout_ms` (an hour; at most a day), `owner` | `job` |
| `job_wait` | `job`, and optionally `owner`, `stdout_from`, `stderr_from`, `timeout_ms` (0; at most 10 minutes), `max_output_bytes` (64 KiB; at most 1 MiB) for each stream | `state` (`running` or `exited`), for an ended job what `exec` gives, `stdout_next`, `stderr_next`, `stdout_lost`, `stderr_lost`, `more` |
| `job_kill` | `job`, and optionally `owner` | `ended_it`: whether this request ended it, and what `exec` gives |

Error codes: `bad_request`, `busy`, `conflict`, `exec_failed`, `internal`, `killed`, `not_a_directory`, `not_a_file`, `not_found`, `outside_tree`, `permission`, `too_large`.

## Commands

While a command runs, its output comes as `{"id","type":"stdout" or "stderr","seq","data_b64"}`, with `seq` counting both streams from 1, and all of it before the final frame. A `job_wait` frame also says at which byte of its stream it starts, as `offset` (left out for 0). The host ends the connection on a frame that is out of order or cannot be read. Output past a stream's limit is read and dropped, and the result says so.

A command runs in a session of its own, with `/dev/null` as its input and an environment built for it: `PATH`, `HOME` (the work tree), `LANG`, `TMPDIR` and what `env` adds. Nothing of the host's is passed on. `argv[0]` is looked up in the executor's fixed `PATH`; there is no shell unless `argv` names one. When the command ends, runs out of time or is killed, so is every process that it started: each one in the session, whichever process group it moved to, as the command that `timeout` runs does, and each one that still carries the request's `WANDA_REQUEST` variable, whichever session it moved to, as a daemon does. Where something still holds the output after the command exits, this happens two seconds later. Only a process that both starts a session of its own and clears its environment lives on until the machine goes.

## Jobs

A job is a command that outlives the request that started it, run and cleaned up as `exec` runs one. It belongs to the `owner` that started it: any other is told that there is no such job. The host names the session as the owner. 16 run at once. The last 1 MiB of each stream is kept, and a reader that asks for what was dropped is told how many bytes are gone. The 32 jobs that ended last are remembered. A job ends when its time is up, on `job_kill` or when the executor ends in an orderly way (its host closes or it is signalled), and its id, 8 random bytes, names nothing afterwards. **An executor that is killed outright cannot end what it started**, and neither a job nor its time limit is then enforced; in a guest the next start ends them (`--sole`). The host ends a job whose `job_start` caller is killed or crashes, since such a caller has not handed the id on.

`job_wait` gives the output from the offsets it is asked for, as it comes, until the job has ended, `timeout_ms` has passed (with 0 it does not wait) or a stream has given `max_output_bytes`. An ended job is reported `exited` even while `more` says that output remains. Ending the wait leaves the job running.

## Files

A path is relative to the work tree and at most 4,096 bytes. It is cleaned by its text first, so `a/../b` is `b`. A path that leads out of the tree, by its text or through a link, is refused. A relative link that stays inside is followed by `read`, `list` and `cwd`; an absolute link is refused wherever it points.

`read` takes regular files of at most 64 MiB. A read by lines gives whole lines; a first line longer than the limit is given in part and marked `cut`. `write` replaces a whole file in one step, and only the file that the caller expects: `expect_hash` is the SHA-256 of the current content in hex, or `absent` to make a new file, with its directories. A file that is replaced keeps its permissions and sticky bit, not its set-user-ID or set-group-ID bit, and its owner when the executor runs as root; extended attributes and other hard links to it are not kept. A link is not written through, whether it is the file itself or a directory on the way to it, and a path that ends in `/` is not a file. The new content and then the new name are synced to disk before the answer; a directory that cannot be synced once the file is replaced is logged, and the write still succeeds. `list` gives the first entries in name order, and counts names that are not UTF-8 in `skipped`. A staging file (`.wanda-*.tmp`) that a killed executor left is removed at start, within a time and size bound. The new content is written before the check, and the check and the replacement are not one step against a command that writes the same file at that moment.

`search` matches RE2 expressions, which take linear time, against each line without its line end, in files in name order. It does not follow links, and enters `.git` only when `path` names it or is inside it. It stops after 200,000 entries and says `truncated`; `skipped` also counts names that are not UTF-8. A `glob` without a `/` is matched against a file's name, and one with a `/` against its path below `path`, where a part `**` takes any number of directories. It reads at most 20,000 files and 256 MiB, none over 8 MiB, skips files with a null byte early on, and gives lines of at most 2,000 bytes and 256 KiB of them in all.

## The host's tools

`Wanda.Executor.Guest` offers the model the tools below. `Wanda.Executor.Guest.tools/1` declares each with its effect class, decision, description and JSON schema; the core is given only what it uses. `shell` and `job_start` ask for approval unless the host says otherwise (SPEC section 7). `edit` and `write` are allowed; a host that approves commands one by one can make them ask too, since a change to a file can change what an approved command does: an approval is of the command's text, not of the files that it runs. The operator's rules replace any of these decisions, and plan mode runs only the reads ([HOST.md](HOST.md#policy-plan-mode-and-questions)); `job_kill` counts as one, so that a session can end its own jobs there. `edit` and `write` refuse any path under `.git`, where a change could run at the next command.

| Tool | Arguments | What it does |
|---|---|---|
| `read` | `path`, and optionally `from`, `limit` (2,000 lines) | Numbered lines of a text file, at most 256 KiB, with the file's `tag` |
| `list` | optionally `path`, `limit` | The entries of a directory |
| `search` | `pattern`, and optionally `path`, `glob`, `ignore_case`, `limit` | The matching lines of each file, with its `tag` |
| `edit` | `path`, `tag`, `edits` | Replaces or adds lines by their numbers in the version with `tag` |
| `edit` | `path`, `old`, `new` | Replaces one piece of text that is there once. An empty `old` makes a new file |
| `write` | `path`, `content` | Makes a file, or replaces one that was shown whole |
| `shell` | `command`, and optionally `cwd`, `timeout_ms` (120,000; at most 600,000) | Runs `/bin/sh -c`; 128 KiB of each stream is kept |
| `job_start` | `command`, and optionally `cwd`, `timeout_ms` (an hour; at most a day) | Starts `/bin/sh -c` as a job |
| `job_poll` | `job` | What the job has written since the model last looked |
| `job_wait` | `job`, and optionally `timeout_ms` (60,000; at most 600,000) | The same, after waiting for the job to end |
| `job_kill` | `job` | Ends the job |

Each piece of a command's or a job's output is passed to subscribers as it arrives.

### Which lines may be changed

A result that shows lines says which: the file's `tag` (the start of its SHA-256), the full hash and the runs of lines shown whole. Before a file is changed, the host reads that back from the model's context, counting only results that came before the reply that asks for the change. Nothing else is kept, so it holds after a restart, and a line that has left the context is no longer counted.

- **By line.** The tag names the version whose numbers the edit uses. The file must still be that version, byte for byte, and every line that is replaced, or added after, must have been shown. The core decides this from the line numbers alone (`edit.check` in [PROTOCOL.md](PROTOCOL.md)), and a core that cannot be asked allows nothing. The result shows the lines around each change with their new numbers; only those are known of the new version.
- **By text.** For models that handle line numbers badly. The current version must have been shown, and so must the lines the text covers. Where the text is not there byte for byte, it is matched line by line without the white space at the ends of lines, or with one same indentation more or less, which the new lines then take too. It must still match once only.
- **Whole file.** `write` replaces a file only if every line of its current version was shown. A new file, and what `write` itself wrote, count as shown.

An edit keeps the byte order mark, a missing last line end and the end of every line that it does not change; new lines end as the line that they replace, or their neighbour. `edit` takes files of at most 1 MiB. A line over 2,000 bytes, or one with a `\r` of its own at its end, is never shown whole, so it cannot be changed by number, and a file with one cannot be replaced by `write`.

### Waiting and cancelling

A call that the session cancels has its command killed, and so has one whose task or session dies. Steering does not interrupt a command: the core interrupts only reading tools. It does interrupt `job_wait`, which then gives what there is and leaves the job running. A job is not ended by a cancel of the turn: it ends by its time, `job_kill` or with the executor. A call that runs when the executor dies fails; a supervisor starts `Wanda.Guest` again for the calls after it, and the jobs of the old one are gone.

## What this does not do

- One `Wanda.Guest` serves every session that its host is configured with. Each session has its own jobs, but they share the work tree, the processes' user and the limits. A guest for each session, without a network unless granted, is Phase 10.
- `resume`, which replays frames after a dropped connection, comes with a connection that can drop (Phase 10).
- Nothing wakes a session when a job ends (the inbox of SPEC section 8.3).
- The planner that decides edits is proved to end without panicking, like the rest of the core; that it accepts only shown lines is tested, not proved. That no path leaves the work tree is the executor's `os.Root`, not a proof.
