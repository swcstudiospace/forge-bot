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

A session calls the model, the executor, the approver, the questioner and the hooks through the behaviours `Forge.Provider`, `Forge.Executor`, `Forge.Approver`, `Forge.Questioner` and `Forge.Hooks`, each in a task of its own. With no approver configured, a call that needs one is refused. A cancel kills what runs; what had already answered keeps its content, such as the name of a job that started. A call's output reaches subscribers as it arrives, as `{:output, call_id, output}`; it is not journalled, only the result is.

## Policy, plan mode and questions

What a call may do is decided by the core ([PROTOCOL.md](PROTOCOL.md#the-policy)). The host gives it three things as each turn opens.

- **The declarations.** Each tool declares its effect class and may declare a decision.
- **The operator's rules** (`policy`, a `Forge.Policy`): a decision for each tool that they name, in place of the declared one. They are read at each turn, so a change holds from the next. `Forge.Policy.JsonFile` reads them from a file. When they cannot be read, within 2 s, every tool is denied for that turn.
- **The mode.** `Forge.Host.mode/3` puts a session in plan mode or takes it out. The change is journalled before it holds, so it outlives a restart. It holds at once for every call that has not started, and an approval that is open when plan mode starts is refused. A call or a background job that is already running is not ended.

`clarify` (`Forge.Clarify`) is the host's own tool: the model puts a question, the configured `Forge.Questioner` answers it, and the executor never sees it. It is a pure wait, so a new message from the operator sets it aside. A question is not a permission, and an answer allows nothing. With no questioner, the model is told that no one is there.

Approvals are of one call. The approver sees the arguments that will run, and nothing is remembered for the next call. An approval of a command is of its text, not of the files that it runs: where that matters, make `edit` and `write` ask too. None of this is a sandbox; the guest is (SPEC section 11).

## The journal

One file for each session, `<root>/<session>/journal.log`: a run of frames, each a 4-byte length, a 4-byte CRC-32 and a JSON object `{seq, parent, at, entries}`. A frame is one commit and is made durable before anything acts on it. A last frame that a crash cut short is removed when the journal is next opened. A damaged frame with more behind it stops the session from starting at all.

| `kind` | Written when |
|---|---|
| `accepted` | An input arrives, before the caller is told |
| `turn_started`, `turn_ended` | A turn begins and ends |
| `input`, `assistant`, `result`, `note` | The core journals a row; the host adds the content it holds |
| `model_request` | Before the model is asked |
| `empty_reply` | A reply has neither text nor calls, before the core is told |
| `approval_requested`, `approval_answered` | Before the approver is asked, and before the core is told its answer |
| `expired` | Something did not answer by its deadline |
| `started` | Before a call runs |
| `outcome` | A call answers, before the core is told |
| `busy`, `rest`, `stable` | An attempt begins, ends cleanly, or has lasted long enough |
| `gave_up`, `revived`, `suspended`, `resumed` | |
| `mode` | The operator changes the mode, before the core is told |

The queue, the turn in progress and the model's context are all folds over these entries (`Forge.Projection`). `parent` is kept so that the log can become a tree when branching is built.

## One writer

A session holds a lease: a file `lease.<epoch>`, made with a hard link so that only one claimant gets each epoch. It names the holder by process id, start time and boot. Every commit checks that no later epoch exists and that the file ends where the writer left it.

## After a crash

| The last row of the open turn | The next process |
|---|---|
| None | Opens the core with the queue |
| `input`, or results the model has not seen | Asks the model again (`resume`) |
| `assistant` with a call that waits for an approval | Asks for the approval again; it runs only on the new answer |
| `assistant` with calls that have no result | Reports them in `unfinished`, then asks the model |
| `assistant` without calls, or `note`, or a successful tool that ends the turn | Ends the turn |

A call that started is never run again. It is reported `unknown`, or `ok` or `failed` if its outcome was journalled. A call that had not started is reported `skipped`, or `denied` if its approval had been refused, unless it waits for an approval. If a tool that ends the turn had succeeded, the turn ends.

The guards go on from where they were: the limit of model calls counts every request that was journalled, and the counts of repeated batches, cut replies and empty replies are folded from the journal. A turn that is at its limit ends `iteration_limit`, and the queue waits. Where a held batch and the batch before it are too large to hand over together, the repeat count starts again.

## Deadlines

Each thing that a session waits for has a deadline (`deadlines`): 10 minutes for the model, 1 minute for a hook, 30 minutes for a call and 24 hours for an approval or a question. What misses it has its task killed and counts as failed, refused or stopped. The journal says so, and the turn ends held: what is queued waits for the next input.

## Restarts

A warden starts a dead session again after 250 ms, doubling to 30 s. A session is given up after more than five attempts in a row that did not come to rest or last 30 s. That is written to the journal, so a restart of the host does not revive it; only `Forge.Host.revive/2` does. `revive/2` also tries again to start a session that is down for another reason, such as a held lease. A damaged journal stays refused.

At boot, only a journal that shows unfinished work from the last 24 hours starts its session, one at a time.

## What this does not do

- Model deltas go from the provider to the subscribers and do not pass through the core.
- A call that is cancelled has its task killed. Whatever that task started outside the BEAM is the executor's to stop, which the guest executor does ([EXECUTOR.md](EXECUTOR.md)).
- The journal is read whole when a session starts, and nothing is ever removed from it until compaction is built. `max_journal_bytes` (256 MiB) bounds it: a full session refuses new inputs, and content that does not fit is not kept.
