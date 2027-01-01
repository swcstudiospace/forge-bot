# The host, version 1

How a session is kept and taken up again. The design is in [SPEC.md](SPEC.md) section 8; this page is what Phases 6 to 9 built. The host's side of the pipe to the core is [PROTOCOL.md](PROTOCOL.md).

## Processes

```
Wanda.Host (rest_for_one)
├── Registry: the wardens, by session
├── Registry: the subscribers, by session
├── DynamicSupervisor
│   └── Wanda.Warden, one for each session
│       └── Wanda.Session: its journal, its core process and its tasks
└── Wanda.Recovery: runs once at boot
```

A session calls the model, the executor, the approver, the questioner and the hooks through the behaviours `Wanda.Provider`, `Wanda.Executor`, `Wanda.Approver`, `Wanda.Questioner` and `Wanda.Hooks`, each in a task of its own. With no approver configured, a call that needs one is refused. A cancel kills what runs; what had already answered keeps its content, such as the name of a job that started. A call's output reaches subscribers as it arrives, as `{:output, call_id, output}`; it is not journalled, only the result is. A provider or an executor that emits waits until the session has taken what it emitted.

## Options

`Wanda.Host.start_link/1` raises for an unknown or missing option, for a tool that the core would refuse, for a `work_tree` that is not a path, and for a core that is not there or is not executable (including a machine without AVX2 and without `qemu-x86_64`).

Each task has a time limit, set by `timeouts`. One that runs out is killed and counts as failed.

| Task | Default | When it runs out |
|---|---|---|
| `model` | 10 minutes | The turn ends `provider_failed` |
| `tool` | 30 minutes | The call failed and may have had effects |
| `hook` | 1 minute | The hook says stop |
| `approval` | 24 hours | The call is refused |
| `question` | 24 hours | The model is told that no answer came |

A tool's own limits, such as those of a command in the guest, are shorter than the `tool` limit and are the ones meant to apply.

## Context and compaction

The system prompt (`system`) and the tool definitions (names, descriptions and parameters) are journalled once, as the `prefix`, and the system row of every request is built from that entry, so it stays byte for byte the same across turns, restarts and compaction and a provider can cache it. When the configured definitions later differ, the next turn tells the model in a `notice` message; the system row does not change. The core judges calls by the current tools and policy, whatever the prefix says.

`window` is the model's context window in tokens, 1,000 to 1,000,000; a token is estimated as four bytes. With one, the host asks the core before each request what to change (`compact.plan`, [PROTOCOL.md](PROTOCOL.md)). From 80% of the window the core plans down towards 50%: it drops the bodies of results that a later successful call of the same tool and arguments replaced (never a job's, whose reads hold only new output) and of old results, trims old replies, and replaces the middle rounds with a summary; if the context is still over the window it trims the newest results. A cut that would not shrink the context is left out, and one keeps the operator's latest input. A round is never split, so no call is parted from its result, and the first round is never cut. The summary is the provider's (`summarise/3`), or a note that the host writes when there is none. Each change is journalled as `compacted` before the model is asked. A cancel or a crash while the summary is made leaves no half of it.

A provider that answers `{:error, :context_overflow}` gets the request once more, compacted as far as the core can; a second overflow, or nothing left to change, ends the turn `provider_failed`.

`history_search` (`Wanda.History`) is the host's own tool, and its name is reserved: a declared tool of that name that differs from `Wanda.History.declaration/0` in anything but `decision` is refused, with or without a window. With a window the host adds it to its tools. It reads the journal, so it finds what compaction has taken out of the context. A session answers its calls one at a time.

Without a window, the default, nothing is compacted. A bridged session ([SPEC.md](SPEC.md) section 13.3) has none.

## Policy, plan mode and questions

What a call may do is decided by the core ([PROTOCOL.md](PROTOCOL.md#the-policy)). The host gives it three things as each turn opens.

- **The declarations.** Each tool declares its effect class and may declare a decision.
- **The operator's rules** (`policy`, a `Wanda.Policy`): a decision for each tool that they name, in place of the declared one. They are read at each turn, so a change holds from the next. `Wanda.Policy.JsonFile` reads them from a file, named by an absolute path, which must be outside the tree that the tools can change: give that tree as `work_tree`, and a policy file inside it is refused at start, as is a core binary inside it. With the guest executor on this machine (`guest`), `work_tree` is required. When they cannot be read, within 2 s, every tool is denied for that turn.
- **The mode.** `Wanda.Host.mode/3` puts a session in plan mode or takes it out. The change is journalled before it holds, so it outlives a restart. It holds at once for every call that has not started, and an approval that is open when plan mode starts is refused. A call or a background job that is already running is not ended.

`clarify` (`Wanda.Clarify`) is the host's own tool: the model puts a question, the configured `Wanda.Questioner` answers it, and the executor never sees it. It is a pure wait, so a new message from the operator sets it aside. A question is not a permission, and an answer allows nothing. With no questioner, the model is told that no one is there.

Approvals are of one call. The approver sees the arguments that will run, and nothing is remembered for the next call. An approval of a command is of its text, not of the files that it runs: where that matters, make `edit` and `write` ask too. None of this is a sandbox; the guest is (SPEC section 11).

## The journal

One file for each session, `<root>/<session>/journal.log`: a run of frames, each a 4-byte length, a CRC-32 of the length, a CRC-32 of the payload and a JSON object `{seq, parent, at, entries}`. A frame is one commit and is made durable before anything acts on it; for a new log its directory and that directory's parents are synced too. A last frame that a crash cut short is removed when the journal is next opened: the host logs an error and appends the bytes it cut to `journal.log.torn` beside the log. A damaged frame with more behind it, including a damaged length, stops the session from starting at all, and nothing is changed.

| `kind` | Written when |
|---|---|
| `accepted` | An input arrives, before the caller is told |
| `turn_started`, `turn_ended` | A turn begins and ends |
| `prefix` | With the first turn that finds none: the system prompt and the tool definitions |
| `notice` | With a `turn_started`, when those have changed since the model was last told |
| `compacted` | Before a model request whose context does not fit the window |
| `input`, `assistant`, `result`, `note` | The core journals a row; the host adds the content it holds |
| `model_request` | Before the model is asked |
| `empty_reply` | A reply has neither text nor calls, before the core is told |
| `approval_requested`, `approval_answered` | Before the approver is asked, and before the core is told its answer |
| `started` | Before a call runs |
| `outcome` | A call answers, before the core is told |
| `busy`, `rest`, `stable` | An attempt begins, ends cleanly, or has lasted long enough |
| `gave_up`, `revived`, `suspended`, `resumed` | |
| `mode` | The operator changes the mode, before the core is told |

The queue, the turn in progress and the model's context are all folds over these entries (`Wanda.Projection`). A `kind` that the fold does not know, as after a rollback to an older host, is ignored. An input whose id a turn has already taken is answered `:ok` and dropped, so a caller that got `interrupted` can send it again. `parent` is kept so that the log can become a tree when branching is built.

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

Hooks are not journalled before they run. After a crash they are run again, so a hook with a side effect can have it twice. An approval is journalled when it is asked for and when it is answered. Only a refusal is final: a call that was approved and had not started is asked about again, so an operator can be asked to approve the same call twice.

A call that started is never run again. It is reported `unknown`, or `ok` or `failed` if its outcome was journalled. A call that had not started is reported `skipped`, or `denied` if its approval had been refused, unless it waits for an approval. If a tool that ends the turn had succeeded, the turn ends.

The guards go on from where they were: the limit of model calls counts every request that was journalled, and the counts of repeated batches, cut replies and empty replies are folded from the journal. A turn that is at its limit ends `iteration_limit`, and the queue waits. Where the calls that wait for an approval and the last batch are too large to hand over together (768 KiB of arguments), the repeat count starts again.

## Restarts

A warden starts a dead session again after 250 ms, doubling to 30 s. A session is given up after more than five attempts in a row that did not come to rest or last 30 s. That is written to the journal, so a restart of the host does not revive it; only `Wanda.Host.revive/2` does. `revive/2` also tries again to start a session that is down for another reason, such as a held lease. A damaged journal stays refused, and a session that was never made is `unknown_session`.

If no core can be started as a turn opens, the turn ends `incomplete_response` and the queue waits for the next input; this is not counted towards giving the session up. A turn that has calls without a result is retried instead, since only a core can settle them.

At boot, only a journal that shows unfinished work from the last 24 hours starts its session, one at a time.

## What this does not do

- A step of the core is not preempted: while one runs, for at most 30 s, requests to the session wait.
- Model deltas go from the provider to the subscribers and do not pass through the core.
- A call that is cancelled has its task killed. Whatever that task started outside the BEAM is the executor's to stop, which the guest executor does ([EXECUTOR.md](EXECUTOR.md)).
- The journal is read whole when a session starts, and nothing is ever removed from it: compaction changes only what the model is given. `max_journal_bytes` (256 MiB) bounds it: a full session refuses new inputs, and content that does not fit is not kept.
