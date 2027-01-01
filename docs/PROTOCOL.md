# Core protocol, version 1

How the host and one core process talk. The design is in [SPEC.md](SPEC.md) sections 4 and 5; this page is what Phases 4 to 9 built.

## Frames

A frame is a 4-byte big-endian length and then that many bytes of payload, on the core's standard input and output (Erlang's `packet: 4`). A payload is at most 1,048,576 bytes, either way.

## Envelope

A payload is one JSON object with exactly these five fields, in any order:

| Field | Value |
|---|---|
| `v` | `1` |
| `seq` | A whole number from 0 to 2^64 - 1, without a sign, a point or an exponent |
| `type` | A string, written without a backslash |
| `run_id` | A string of at most 128 bytes as written |
| `body` | An object |

The five names are written without a backslash, and none is repeated. The `seq` of a frame from the core counts the frames that it wrote itself, from 0. Its `run_id` is that of the frame it answers.

## Events

One process runs one turn. The first `open` that is accepted names the run; a later event or `echo` with another `run_id` is refused. No two tools may share a name.

An id or a tool name is a string of 1 to 128 bytes, written without a backslash. A body with a missing, mistyped, repeated or unknown field is refused, except inside `content` and `args`. The core does not read `content`. Of `args` it reads only the names at the top of an object: a name that is repeated or written with a backslash settles that call as `bad_arguments`.

| `type` | Body | Meaning |
|---|---|---|
| `open` | `tools`, `max_model_calls`, and optionally `hooks`, `unfinished`, `queued`, `resume`, `on_result`, `mode`, `counted`, `previous` | Starts the turn |
| `input` | `id`, `lane`, `source`, `content` | Something for the turn |
| `model.delta` | `content` | Part of a reply |
| `model.done` | `stop`, and optionally `text`, `calls`, `usage` | The reply |
| `model.error` | optionally `message` | The request failed |
| `tool.result` | `id`, `ok`, `content` | A call ended |
| `journal.ack` | `n` | The rows of that append are durable |
| `approval.answer` | `id`, `approved` | |
| `hook.result` | `stop`, and for `before_tool` `id` and optionally `args` | |
| `mode` | `mode` | The operator changed the mode |
| `cancel` | empty | Ends the turn |

- **`open`**: each tool has `name` and `class` (`read`, `write`, `execute`, `external`), and optionally `decision` (`allow`, `ask`, `deny`; see [The policy](#the-policy)), `interruptible`, `ends_turn` and `required` (names that the arguments must have). `hooks` lists any of `before_model`, `before_tool`, `stop`. `max_model_calls` is from 1 to 1,000,000. `unfinished` lists calls that an earlier process journalled without a result, each with `id`, `name` and `started`, and no `id` twice; a started call whose outcome the host recorded also has `ok`, and is reported `ok` or `failed`. A call that has not started may have `args`, the arguments that it waited to have approved, or `refused` set to `true`, not both: a refused one is reported `denied`. When any call has `args`, no result is journalled at once: each such call is asked about again (`approval.request`) and runs only on the new answer, one that the policy would now allow without asking is reported `skipped`, and the rest are settled as above, all in one append once the batch is done. When a tool with `ends_turn` is reported `ok`, the turn ends after the rows. `queued` lists what the host still holds for the session, each with `id`, `lane` and `source`, at most 256 and no `id` twice: it is queued before anything is admitted. `resume` asks the model to answer what is already journalled, after any `unfinished` rows and with any queued steering and asides. `on_result` says that the last journalled row is a result: if the turn then ends before the model answers, the core writes the closing `note` first. `mode` is `work` (the default) or `plan`.
- **`counted`**, **`previous`**: where the guards of a turn that is taken up stand. `counted` has `model_calls` (requests already made, out of `max_model_calls`), `cuts` and `nudges` (cut and empty replies in a row) and `repeats` (how often the batches before the last one were the same as it), all four. `previous` is the last batch, each call with `name` and `args`, at most 128 calls and 512 KiB of arguments. Without them the guards start from nothing.
- **`input`**: `lane` is `steering`, `aside`, `follow_up` or `continuation`; `source` is `operator` or `runtime`. A second input with a queued id replaces it, whatever its lane or source, and takes its place at the back. At most 256 wait.
- **`model.done`**: `stop` is `end`, `tool_use`, `length` or `other`. Each call has `id`, `name` and `args`. At most 128 calls and 512 KiB of arguments, and no `id` twice: a reply that repeats one is refused whole with `invalid_event`, so nothing of it is journalled. Arguments with more than 1,024 names at the top settle their call as `bad_arguments`.
- **`model.delta`**: `content` is at most 1,044,480 bytes as written, so that the frame that passes it on fits.
- **`hook.result`**: for `before_tool`, `id` is that of the `hook.invoke` it answers; an answer with another `id` or none is refused with `unknown_call`. The other points take no `id`.
- **`required`** is a presence check: the arguments must be an object that has those names. The core checks no types or ranges; the host's executors do, so an operator can be asked to approve a call that the executor then refuses.
- **`seq`**: the core requires the host's and does not otherwise read it.

## The policy

The core decides what each call may do from the effect class of its tool, the `decision` that `open` gave for it and the mode, and from nothing that a model or a hook wrote (SPEC section 7).

| Class | No `decision` | `allow` | `ask` | `deny` |
|---|---|---|---|---|
| `read` | runs | runs | asks | denied |
| `write` | asks | runs | asks | denied |
| `execute` | asks | runs | asks | denied |
| `external` | denied | **asks** | asks | denied |

- In `plan` mode every class but `read` is denied, whatever its `decision`. A `read` is judged as in the table.
- An external action never runs without an approval of that very call. No approval is kept.
- A `mode` event holds for every call that has not started. A call judged before it is judged again when its turn to run comes, and when its approval is answered, so an approval does not outlive the mode that it was asked in. A call that is running is not ended.
- A denied call is journalled `not_executed` with `why` `denied`, and the turn goes on.

## The edit check

`edit.check` asks whether an edit may be applied (SPEC section 6.2). It is not an event of the turn: it is answered in any state and changes nothing. The host starts a core for the question.

Its body is `lines` (how many the file has), `shown` (at most 4,096 runs of lines that the model was shown) and `edits` (at most 256 parts). Each run and part is `[start, end]`: lines counted from 0, the end left out. A part with `start == end` inserts before line `start`, and any other replaces its lines.

The core answers `edit.accepted` (`{}`) only if every part is inside the file, the parts are in the order of the file and do not overlap (two insertions at one place do), every replaced line is in `shown`, and each insertion has the line before it, or for the start the first line, shown. The host gives the runs in order and joined. Otherwise it answers `edit.refused` with `reason` (`no_edits`, `too_many`, `out_of_range`, `unseen_lines`, `overlap`), `edit` (which part, from 0) and `line` (from 0). More runs or parts than the limits is refused with `too_many`; a body that does not fit is answered as any other, with `invalid_event`. With joined runs a part lies in one run or in none, so the host sends only the runs that hold a part's first line, or the line before an insertion.

## The compaction plan

`compact.plan` asks what to take out of a context that outgrows its window (SPEC section 9). Like `edit.check` it is not an event of the turn: it is answered in any state and changes nothing. The core sees the kind and the size of each message and never its content; the host carries the plan out.

Its body is `window` (1 to 100,000,000 tokens), `prefix` (the tokens of the system prompt and tool definitions, 0 without them), `overflow` (whether the model refused the context as too long) and `messages`: at most 65,536 `[kind, tokens]` pairs, the oldest first. A kind is `u` (an input or a notice), `a` (a reply), `t` (a tool result), `x` (a tool result that a later one replaces) or `s` (a summary). Every field is required. A body that does not fit is answered with `invalid_event`.

The core answers `compact.planned` with `drop` and `trim`, lists of message indices from 0, ascending; `cut`, which is `[from, to]` for the messages from `from` up to but not `to`, or `[]`; and `budget`, the most tokens that the summary of the cut may take (0 without one). No index is in both lists, and neither holds one inside the cut.

A round starts at the first message, at a `u` or `s` that follows neither, and at an `a` that follows a `t`, `x` or `a`. Only whole rounds are cut, so a call keeps its result. The total is `prefix` and every message. Without `overflow`, a total of at most four fifths of the window gets an empty plan. Otherwise the steps below run in order. It *must compact* while `overflow` holds or the total is over half of the window. The recent rounds are those from the earliest round start after which the messages hold at most a quarter of the window, and at least the newest round; under `overflow` only the newest round.

1. Every `x` before the newest round of more than 128 tokens is dropped. Then, while it must compact, each older `t` or `x` of more than 128 tokens before the recent rounds is dropped, the oldest first. A dropped result counts 128 tokens.
2. While it must compact, each `a` of more than 512 tokens before the recent rounds is trimmed, the oldest first. A trimmed message counts 512 tokens.
3. If it must compact, the rounds after the first and before the recent ones are cut, if they hold more tokens than the budget: a tenth of the window, at most 8,192. The cut then counts the budget.
4. While `overflow` holds or the total is over the window, each `t`, `x` or `a` of the newest round of more than 512 tokens is trimmed, the oldest first.

## Effects

| `type` | Body | The host |
|---|---|---|
| `journal.append` | `n`, `rows` | Appends the rows durably, then sends `journal.ack` |
| `model.request` | `call`, `nudge` | Asks the model; `nudge` after an empty reply |
| `tool.execute` | `calls` | Runs these calls, which may run together |
| `tool.interrupt` | `id` | Ends that call's wait; its `tool.result` still comes |
| `approval.request` | `id`, `name`, `args` | Asks the operator |
| `hook.invoke` | `point`, and for `before_tool` the call | Runs the hooks |
| `event.emit` | `kind`, `content` | Passes it on; nothing waits for it |
| `turn.end` | `reason`, `completed`, `unadmitted` | Keeps the named inputs queued |
| `error` | `reason` | |

Rows name what the host already holds; they carry no message text or tool output.

| `row` | Fields |
|---|---|
| `input` | `id`, `lane`, `source` |
| `assistant` | `calls` (each `id`, `name`, `args`, as they will run) |
| `result` | `id`, `name`, `status`: `ok`, `failed`, `not_executed`, `may_have_had_effects`, `unknown`; with `not_executed` a `why`: `denied`, `unknown_tool`, `bad_arguments`, `cancelled`, `skipped`, `reply_cut`, `repeated` |
| `note` | `reason`: closes a turn that would otherwise end on a result |

## The turn

- An input is admitted when the core journals its row. Nothing that depends on rows is asked for before they are acknowledged.
- Steering and asides are admitted before each request to the model; follow-ups when the turn would stop; continuations after follow-ups. The core treats an aside exactly as steering.
- Arguments are checked after the `before_tool` hook. The row, the approval and the execution carry the same bytes.
- Calls in a row that only read are executed together. Every other call runs alone, in order.
- A reply cut for length runs none of its calls. With calls, the model is asked again and the third cut in a row ends the turn; with none, the turn ends at once (`output_limit`).
- A tool with `ends_turn` ends the turn once it has succeeded, and the calls after it are skipped. A failed one does not.
- A batch with the same names and arguments as the two before it is not run. Batches are compared as they would run, after `before_tool`, with the white space between tokens left out. The count starts again when the mode changes and when an input from the operator is admitted.
- A reply with neither text nor calls is asked for twice more, then the turn ends (`incomplete_response`).
- `turn.end` has one `reason` from the closed set of SPEC section 4. Only `text_response` is `completed`. The `goal_*`, `budget_exhausted`, `policy_refused` and `approval_refused` reasons are reserved for later phases.

The transcripts in [core/conformance](../core/conformance/transcripts) show each invariant of SPEC section 5.2.

## Errors

| It reads | It answers | Then |
|---|---|---|
| `echo` | The same payload, byte for byte; after `open`, only with that run's `run_id` | Goes on |
| A `type` that is not listed here | `unknown_type` | Goes on |
| A payload that is not JSON | `invalid_json` | Goes on |
| JSON that is not an envelope | `invalid_envelope` | Goes on |
| A body that does not fit its type | `invalid_event` | Goes on |
| Another run's `run_id` | `wrong_run` | Goes on |
| An event that does not fit the turn | `not_open`, `already_open`, `turn_over`, `unexpected_event`, `unknown_call`, `wrong_ack` or `queue_full` | Goes on |
| Another `v`, in any frame | `unsupported_version` | Exits 4 |
| A length over the limit, read or about to be written | `frame_too_large` | Exits 3 |

## Exit statuses

| Status | Meaning |
|---|---|
| 0 | The input ended between frames |
| 2 | The input ended inside a frame, or could not be read |
| 3 | A frame's length, read or to be written, was over the limit |
| 4 | The frame was for another protocol version |
| 5 | The answer could not be written |

## JSON

The parser reads RFC 8259 JSON. It refuses more than that standard in two ways: arrays and objects nest at most 64 deep, and a string holds only valid UTF-8 and whole surrogate pairs, so a lone surrogate escape such as `\uD800` is refused.

## What is proved

The crates in `core/protocol` (parser, envelope, event bodies and effects), `core/turn` (the turn loop), `core/edit` (the edit check) and `core/compact` (the compaction plan) are `#![total]`. Building them proves that no function in them panics and that each one ends, for every input. The proof does not cover:

- running out of memory. A payload is at most 1 MiB, and the parser does not recurse;
- the frame loop in `core/main`, which does IO and is not total;
- whether the effects are the right ones, the invariants of SPEC section 5.2 included. The transcripts and tests check those, not proofs;
- what Rattle's own proofs do not cover ([its threat model](https://github.com/anthropics/rattle/blob/3237c1496bb7566637d2bacf51c67d8c984d4e56/rattle/docs/THREAT_MODEL.md)).
