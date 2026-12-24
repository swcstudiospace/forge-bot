# The host, version 1

How a session is kept and taken up again. The design is in [SPEC.md](SPEC.md) section 8; this page is what Phase 6 built. The host's side of the pipe to the core is [PROTOCOL.md](PROTOCOL.md).

## Processes

```
Forge.Host (rest_for_one)
├── Registry: the wardens, by session
├── Registry: the subscribers, by session
├── DynamicSupervisor
│   └── Forge.Warden, one for each session
│       └── Forge.Session: its journal, its core process and its tasks
└── Forge.Recovery: runs once at boot
```

A session calls the model, the executor, the approver and the hooks through the behaviours `Forge.Provider`, `Forge.Executor`, `Forge.Approver` and `Forge.Hooks`, each in a task of its own. With no approver configured, a call that needs one is refused. A call's output reaches subscribers as it arrives, as `{:output, call_id, output}`; it is not journalled, only the result is.

## The journal

One file for each session, `<root>/<session>/journal.log`: a run of frames, each a 4-byte length, a 4-byte CRC-32 and a JSON object `{seq, parent, at, entries}`. A frame is one commit and is made durable before anything acts on it. A last frame that a crash cut short is removed when the journal is next opened. A damaged frame with more behind it stops the session from starting at all.

| `kind` | Written when |
|---|---|
| `accepted` | An input arrives, before the caller is told |
| `turn_started`, `turn_ended` | A turn begins and ends |
| `input`, `assistant`, `result`, `note` | The core journals a row; the host adds the content it holds |
| `started` | Before a call runs |
| `outcome` | A call answers, before the core is told |
| `busy`, `rest`, `stable` | An attempt begins, ends cleanly, or has lasted long enough |
| `gave_up`, `revived`, `suspended`, `resumed` | |

The queue, the turn in progress and the model's context are all folds over these entries (`Forge.Projection`). `parent` is kept so that the log can become a tree when branching is built.

## One writer

A session holds a lease: a file `lease.<epoch>`, made with a hard link so that only one claimant gets each epoch. It names the holder by process id, start time and boot. Every commit checks that no later epoch exists and that the file ends where the writer left it.

## After a crash

| The last row of the open turn | The next process |
|---|---|
| None | Opens the core with the queue |
| `input`, or results the model has not seen | Asks the model again (`resume`) |
| `assistant` with calls that have no result | Reports them in `unfinished`, then asks the model |
| `assistant` without calls, or `note`, or a successful tool that ends the turn | Ends the turn |

A call that started is never run again. It is reported `unknown`, or `ok` or `failed` if its outcome was journalled. A call that had not started is reported `skipped`.

## Restarts

A warden starts a dead session again after 250 ms, doubling to 30 s. A session is given up after more than five attempts in a row that did not come to rest or last 30 s. That is written to the journal, so a restart of the host does not revive it; only `Forge.Host.revive/2` does. `revive/2` also tries again to start a session that is down for another reason, such as a held lease. A damaged journal stays refused.

At boot, only a journal that shows unfinished work from the last 24 hours starts its session, one at a time.

## What this does not do

- The repeat, cut and nudge counts of a turn start again when it is taken up.
- A turn that is taken up at its limit of model calls may make one more request.
- Model deltas go from the provider to the subscribers and do not pass through the core.
- A call that is cancelled has its task killed. Whatever that task started outside the BEAM is the executor's to stop, which the guest executor does ([EXECUTOR.md](EXECUTOR.md)).
- The journal is read whole when a session starts, and nothing is ever removed from it until compaction is built. `max_journal_bytes` (256 MiB) bounds it: a full session refuses new inputs, and content that does not fit is not kept.
