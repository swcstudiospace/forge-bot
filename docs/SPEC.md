# Wanda specification

- **Status:** draft for owner review, written 22 December 2026 (Sydney). Phases 1 and 3 to 9 of the roadmap are built; [README.md](../README.md) says where it stands.
- **Plan:** [`.planning/ROADMAP.md`](../.planning/ROADMAP.md). **Requirements:** [`.planning/REQUIREMENTS.md`](../.planning/REQUIREMENTS.md).
- **Evidence:** claims about source code come from reading it, not from running it.

## 1. What Wanda is

Wanda is one bot: a ground-up rebuild of Omega Prime that merges the agent logic of Omega Prime, oh-my-pi, prime-agent, Hermes Agent and Evot. It runs for as long as its operator wants, survives crashes and restarts, runs tool calls on a machine of its own, and takes work from the Omega Prime Space and KanbanOS. KanbanOS stays the orchestration interface above it.

### 1.1 In scope

The logic that makes an agent run: the turn loop, input queues, tools, edit engine, policy and approvals, context and compaction, sessions and recovery, skills and memory, subagents, goals and schedules, the plugin harness, the guest machine, the MCP server that serves them to Claude Duet (section 13), and the Phoenix surface the Space connects to.

### 1.2 Out of scope

Model provider implementations, terminal and web product UIs, chat channels (Telegram, Discord, X), the Omega Prime tool families that are not agent logic (lead, mobile, app packs and similar), and KanbanOS itself.

## 2. Sources

| Source | Pinned commit | Licence | How Wanda may use it |
|---|---|---|---|
| Omega Prime | `861e2bf7` | AGPL-3.0 | Code and behaviour. It is the parity reference for the live loop only. |
| oh-my-pi | `be147d6897` | MIT | Code with notices. **Do not** copy `crates/shell/src/bash` until its licence history has been checked. |
| prime-agent | `b386e18e8` | MIT | Code with notices. |
| Hermes Agent | `6875b4abf46` | MIT (one plugin Apache-2.0) | Code and prompt text with notices. Check upstream licences of modules Hermes itself ported. |
| Evot | `cebe8a5e` | **No licence file** | **Ideas only.** Re-implement behaviour in our own words. Its engine derives from yoagent (MIT); copy from yoagent if code is wanted. |
| Rattle | `3237c1496` | per its repository | Toolchain and `std`. |

Wanda is AGPL-3.0, because it ports Omega Prime code. A licence gate in CI rejects any file without a recorded origin when it was ported.

Much of Omega Prime's earlier "three agent port" is not wired into its live loop (21 modules are imported only by tests). Treat those as a behaviour catalogue and port from the MIT originals.

## 3. Architecture

```
 KanbanOS ──► Omega Prime Space (React) ──► Claude Duet (drives the loop, over MCP)
                       │                              │
                       ▼                              ▼
 ┌──────────────────────── Wanda host (Elixir / OTP) ──────────────────────────┐
 │ Phoenix API + Channels   Session supervisors   Journal   Timers   Plugins   │
 │ MCP tool server          Policy enforcement    Mailboxes Jobs     Secrets   │
 └──────┬───────────────────────────┬───────────────────────────┬──────────────┘
        │ port, length-framed       │ vsock / exec, framed      │ port, MCP, HTTP
        ▼                           ▼                           ▼
   Core (Rattle)               Guest machine                Plugin processes
   one OS process per          Asterinas in Kata            Ultrathink, Core,
   active run                  (Linux guest fallback)       Substrate, Swarm, Realm
```

### 3.1 Who owns what

| Plane | Language | Owns | Never does |
|---|---|---|---|
| **Core** | Rattle | Turn state machine, call/result pairing, batch planning, guards, budgets, compaction planning, edit matching, policy decisions | Open a socket to a model, hold a secret, start a process, keep the only copy of state |
| **Host** | Elixir on Erlang/OTP | Sessions, supervision, the journal, timers, queues, subagent trees, plugin processes, secrets, network | Run a tool command |
| **Guest** | A small static executor, in Go ([EXECUTOR.md](EXECUTOR.md)) | Shell, files, search, language tools, background jobs | Hold a credential |
| **Adapters** | Elixir | MCP server, Space API, plugin transports | Contain agent logic |

Why this split: Rattle has no TLS, JSON or way to start a process, a panic kills the process, and it is an unmaintained research preview. So the core is small, pure and crash-only, and everything it needs from the world is a message. OTP supplies restarts but not durable recovery rules, so those are Wanda's own (section 8).

### 3.2 Toolchain constraint

Rattle emits x86-64-v3 code. On a host whose CPU has no AVX2 a Rattle binary can die with an illegal instruction (a test program did), so there the core runs under `qemu-x86_64` user mode. A machine with AVX2 removes the constraint. The port protocol is language-neutral, so a core in another language can replace Rattle without touching the host.

## 4. Core protocol

The core is a deterministic function: **events in, effects out**. Given the same snapshot and event sequence it produces the same effects, which is what makes replay and testing possible.

- **Transport:** Erlang port over stdio, 4-byte big-endian length prefix (`packet: 4`), one JSON object per frame, at most 1 MiB. Larger content goes by reference to a spill file.
- **Envelope:** `{v, seq, type, run_id, body}`. `v` is checked on every frame; an unknown version ends the process with a reason.
- **NIFs are not used.** A fault in native code would take down the whole BEAM.

| Events (host to core) | Effects (core to host) |
|---|---|
| `open` (snapshot, tool schemas, limits, policy) | `model.request` |
| `input` (lane, provenance, content) | `tool.execute` (ordered batch plan) |
| `model.delta`, `model.done`, `model.error` | `journal.append` (must be acknowledged before the next effect that depends on it) |
| `tool.update`, `tool.result` | `event.emit` |
| `approval.answer`, `hook.result` | `approval.request`, `hook.invoke` |
| `timer.fired`, `cancel`, `pause`, `resume` | `child.spawn`, `timer.set` |
| | `tool.interrupt` (end an interruptible wait) |
| | `turn.end` (one reason from a closed set) |

Some questions to the core are answered in any state and are no part of the turn: `edit.check`, and `compact.plan`, which the host asks before a model request and which sees only the kinds and sizes of the messages (section 9).

**Turn end reasons** are a closed enum: `text_response` (the only one that counts as completed), `interrupted`, `stopped_by_hook`, `budget_exhausted`, `iteration_limit`, `output_limit`, `incomplete_response`, `policy_refused`, `approval_refused`, `provider_failed`, `goal_completed`, `goal_paused`, `goal_budget_exhausted`, `goal_stale`.

The JSON parser is total: every input gives a value or an error, never a panic. Building it proves that. Whether it accepts exactly the right inputs is tested, not proved.

## 5. The turn loop

### 5.1 Order

1. Take the session's writer lease.
2. Drain steering into context.
3. Run `before_model` hooks; the first stop wins.
4. Request the model; stream deltas out.
5. On error or abort, end the run; run no tools.
6. Plan the tool batch (pure): reject, dispatch, end segment, or end turn.
7. Execute, then append results in the order the model asked.
8. Run guards, then stop hooks.
9. With no calls and no steering left, take follow-ups, then continuations (goals). Anything returned re-enters the loop.

### 5.2 Invariants

Each gets a conformance test. None of them is proved: the proofs show only that the core does not panic and that each of its functions ends (section 14).

1. Every tool call has exactly one result row, in call order, including calls that were skipped, denied, cancelled or truncated.
2. "Not executed" and "failed" are different states. A call that started and was cut is marked "may have had effects".
3. A reply cut for length runs none of its calls.
4. Tools run because calls are present, whatever the stop reason says.
5. The assistant call row is durable **before** the first tool starts.
6. An assistant call row is never separated from its results, by compaction or anything else.
7. A turn never ends on a tool row.
8. Arguments are validated after any hook rewrote them; history, approval and execution see the same arguments. The core's validation is a presence check: an object with every name the tool requires. Types and ranges are checked by the executor, so an operator can be asked about a call that it then refuses.
9. Queued steering never kills a tool that has side effects; only pure waits are interruptible.
10. A message leaves its queue only when it is admitted. An abort strands no input.
11. A closed or slow event consumer never aborts a run. The transcript checks the core's half, that nothing waits for an answer to an event. The host's half has no test.
12. A recovered call of unknown outcome is reported as unknown and never replayed automatically.

### 5.3 Input lanes

| Lane | Delivered | Effect |
|---|---|---|
| Steering | Next batch boundary | Ends interruptible waits |
| Aside | Step boundary | Ends interruptible waits. Meant to drop itself if stale; today the core treats it exactly as steering and drops nothing |
| Follow-up | When the agent would stop | None |
| Continuation | After follow-up | Produced by goals and autonomy |

Every item carries **provenance** (operator or runtime, and which lane). A later firing of the same job replaces the queued one. Queues are durable and survive restart, including a suspended state.

### 5.4 Guards

- Same ordered batch with the same arguments on a third turn: skip, answer with error results, advise. Also detect A-B-A-B cycles and repeated polling with an unchanged result.
- Reasoning with no text or call: nudge twice, then fail visibly.
- Open plan steps at the end of a run: one nudge per operator message.
- Budgets on model calls, tokens, output and active time (tool waits excluded). Long-running mode replaces the time limit with no-progress caps, never with no limit at all.

## 6. Tools

### 6.1 Contract

A tool is data: name, description, JSON schema, **effect class** (`read`, `write`, `execute`, `external`), whether it may run concurrently, whether its wait is interruptible, whether it ends the turn, and a result size cap. Capabilities are declared data, never defaulted methods, so a wrapper cannot silently drop one.

Pipeline: resolve name → parse arguments → validate → policy → approval → execute → cap and spill → result `{content, is_error, useless, executed, details}`.

Batch rule: calls start together when their effects do not conflict (reads together; writes to different files together); an `execute` or `external` call without a declared scope runs alone.

### 6.2 First roster

| Tool | Runs in | Notes |
|---|---|---|
| `read`, `write`, `list`, `search` | Guest | Offsets, limits, regular expressions, matching lines |
| `edit` | Core matches, guest reads and writes | Hashline edits: a snapshot tag per file, rejection of edits to lines never shown, a full content hash compared before writing. A forgiving replace mode for weaker models |
| `shell`, `job_start`, `job_poll`, `job_wait`, `job_kill` | Guest | Argument list, process group kill on timeout, output streamed live, a long wait detaches instead of killing |
| `plan_read`, `plan_write` | Core | Whole-list replacement, derived from the journal |
| `memory`, `skill_view`, `skill_manage` | Host | Section 9 |
| `agent_spawn`, `agent_message`, `agent_collect` | Host | Section 10 |
| `clarify` | Host | A question to the operator |
| `history_search` | Host | Recovers detail that compaction removed |
| `fetch` | Host | Allow-listed hosts; refuses loopback and private addresses |

## 7. Policy and approvals

- The default is **deny** for `external`, **ask** for `execute` and `write` outside the work tree, and allow for `read`. There is no "approve everything" default, and subagents never get more than their parent.
- Plan mode is an allow-list derived from effect classes, not a deny-list.
- Approval is re-resolved after hooks change a call, and fails closed when the approver or policy cannot be read.
- The guest boundary is the containment. Policy checks are not a sandbox and are never described as one.
- Commands get a built environment, not the host's.
- Operator-owned decisions (merge, deploy, spend, send) are questions, never tool permissions that can be granted once and kept.

## 8. Sessions, journal and running forever

### 8.1 Journal

One append-only log per session, written ahead and `fsync`ed, with a compare-and-append sequence number so two writers cannot interleave. Records form a tree (branch and rewind keep history). Model context is a **projection** of the journal, so compaction never destroys anything. The same log drives resume, search, events and the Space view.

### 8.2 Supervision

Each session is an OTP supervision subtree: session server, core port, provider stream, job watchers.

Restart rules (beyond OTP's own):

- Backoff from 250 ms doubling to 30 s; give up after more than 5 consecutive failures.
- The failure count resets only after 30 s of stable life, not after a successful relaunch.
- Giving up is durable: a later boot does not revive the session.
- Each watcher holds an epoch; a superseded watcher may not act.
- On boot, a dead session restarts only with fresh, durable evidence of interrupted work. Uncertainty never revives. Recovery is rate-limited.
- A dead process is identified by process id and start time, never id alone.

### 8.3 Work that outlives a turn

- **Goals** have a budget and deterministic checks (commands that must pass), with the check files frozen against edits.
- **Schedules** advance the next run time before dispatch, so a crash cannot fire twice.
- **Inbox:** job completions, child results and messages are stored, and one coalesced wake-up is queued, not one turn per event.
- **Quota and provider outage** park the session with a reason; network outages probe slowly and stay cancellable.
- A busy-wait breaker stops a session that polls without progress.

### 8.4 What "highly available" means here

One server gives restart recovery, not high availability. High availability needs at least three scheduler and secret-store members and shared journal storage with fencing. Section 14 keeps the journal interface narrow so that storage can change later.

## 9. Context, memory, skills and learning

- **Stable prefix:** the system row, tool definitions and memory snapshot are frozen at session start and byte-stable, so providers can cache them. Changes are announced in later messages.
- **Compaction ladder** at a threshold of the window: drop bodies of old or `useless` results → prune → summarise the middle → deterministic fallback. A step that would not shrink is left out. It cuts only between rounds, never touches the system row, and allows one recovery retry on a context overflow. The core plans it (`compact.plan`) and the host carries it out. The journal keeps everything, and `history_search` reads it. Only a session with a window is compacted: a bridged one (section 13.3) has none.
- **Memory:** two small curated stores (operator profile, environment facts) with hard size limits, plus full-text search over past sessions.
- **Skills:** `SKILL.md` folders; a name and short description in the prompt, full text on demand, never paginated.
- **Learning review:** after a delivered reply, a restricted fork (memory, skill and read-only tools only) may patch or create a skill or memory entry. The operator's next message cancels it.
- **Skill safety:** read before write, per-skill lock, content scan, lockable and pinnable skills, a content-addressed ledger with single-edit rollback.
- **Curator:** deterministic ageing (stale, then archived, never deleted). Unlike Hermes, Wanda records whether a session that used a skill succeeded, and has no archive quota.

## 10. Subagents

A subagent is a full supervised session with its own core process, journal and budget. It talks to its parent only by messages. Limits: 4 concurrent children, depth 2, each configurable downward per task. A child returns through an explicit `yield` with an optional schema; a child that died is never reported as completed. Parents can park, revive and cancel children; when a parent dies, its children stop before it restarts.

## 11. Guest machine

- **Target:** Asterinas as the guest kernel in a Kata container. The `asterinas/kata-containers` project publishes dated releases with that kernel. A pinned release boots on the target server (Phase 3, run in a privileged container).
- **Fallback:** the same Kata setup with its Linux guest kernel, by configuration. Then plain QEMU. The executor protocol depends on neither.
- **Known limits:** Asterinas 0.19.0 cannot create a named pipe on virtio-fs, fixes the guest IPv4 address, has only placeholder CPU cgroups, fails a write to `memory.max`, does not enforce a process limit, has no `/proc/net`, and lacks some system calls. Limit resources at the virtual machine. The guest job sets no hard CPU limit, so a guest has one virtual CPU, which bounds it whatever its kernel enforces.
- **Network:** guests have none by default. The host drives them over exec (`nomad alloc exec`, [GUESTS.md](GUESTS.md)). A task that needs network gets an isolated per-guest network and an allow-list.
- **Work tree:** one per session, snapshottable, discarded on request. Snapshots are not built yet.

### 11.1 Executor protocol v1

Length-framed JSON. First frame: protocol version and a per-boot token. Requests carry `id`, `op`, and for long operations a `resume_id`.

| `op` | Fields | Reply |
|---|---|---|
| `exec` | `argv, cwd, env, timeout_ms` | `stdout`/`stderr` frames, then `exit` |
| `kill` | `target` | `ok` |
| `read`, `write` | `path, offset, limit` or `path, data_b64, expect_hash` | bytes and hash |
| `stat`, `list`, `search` | `path, glob, pattern, limit` | entries, `truncated` |
| `resume` | `resume_id, after_seq` | replays unacknowledged frames |

Every request gets exactly one final frame, on every path. Paths cannot leave the work tree, including through links. Data is binary-safe. Output is capped per stream and says when it was cut.

## 12. Plugin harness

Plugins attach to the **host**, never to the core. They run as their own OS processes under a supervisor subtree with a circuit breaker and whole-process-group kill. No plugin secret enters the guest.

**Manifest:** name, version, transports (port with JSON lines, MCP, HTTP, Unix socket), tools with effect classes, hooks subscribed, failure policy per hook (`open` or `closed`), required environment variable names.

**Hook points:** `session.start`, `session.end`, `prompt.submit`, `context.build`, `before_model`, `after_model`, `before_tool`, `after_tool`, `turn.stop`, `compact.before`, `compact.after`, `child.start`, `child.end`, `event.publish`, `question.ask`.

| Plugin | Attaches as | Failure policy | Upstream change needed |
|---|---|---|---|
| **Realm** (sandbox) | MCP tools and a sandbox backend | Closed | A `wanda` host id. Its hardening checks read the host's `/proc`, so a virtual-machine backend needs its own checks |
| **Substrate** (memory, coordination) | Remote HTTP and MCP client, never embedded | Open for events, closed for its memory gate | A `wanda` surface |
| **Ultrathink** (planning) | Port at `prompt.submit`, result delivered at the next turn boundary | Open | A `wanda` host id (an unknown host gets an empty plan today) |
| **Core** (GSD phase loop) | Skill, commands and the question queue | Per exit code | A Wanda worker in place of `omp -p` |
| **Swarm** (role agents) | Child sessions; its own app stays a separate node (it loads native code) | Closed gates | A `wanda` runtime |

A shim loads existing Claude Code style hook files. A conformance suite runs every plugin against a fake host before it may attach to a live one.

## 13. Claude Duet, the Space and KanbanOS

### 13.1 Who drives

The owner decided on 24 December 2026 that **Claude Duet drives** the turn loop and Wanda serves its tools to it over MCP. Wanda therefore needs no model provider, and Phase 2, a round trip through a Session Provider, is dropped.

| Mode | Who runs the loop | What Wanda uses |
|---|---|---|
| **Claude Duet drives** (chosen) | Claude Duet, calling Wanda's tools over MCP | Guest, tools, policy, memory, skills, plugins; not the turn loop |
| Wanda drives | Wanda's core; a `Wanda.Provider` answers one model step at a time | Every part of this specification |

The core loop (section 5) and its `Wanda.Provider` seam stay: tests drive them with a scripted model, and a provider can be added without changing them.

The earlier plan asked a Session Provider on the Muse virtual machine for model work. Its source was never read, so its protocol was never verified. The one attempt to send a prompt through the Muse bridge, on 24 December 2026, was queued after about four minutes and never claimed; the bridge takes three requests in flight and ten an hour.

The Omega Prime Space tracks work and does not start agents. Its SDK has `ctx.agent.spawnTask` and `ctx.inference.complete`, which it does not use.

### 13.2 Phoenix surface

Phoenix serves an HTTP API and Channels for the Space and KanbanOS, plus a small LiveView status page (sessions, approvals, events). Until then the connector of 13.3 takes their tasks and the owner's approvals. LiveView cannot render inside the Space's React page: React "server actions" there call Wanda's API. Whether the Space may call outside hosts, open a WebSocket or frame a page is unknown and is tested in Phase 22. Every event is authorised on the server.

### 13.3 The tool server

The [Claude connector](../connector/README.md) is Wanda's MCP server for Claude Duet. The loop is the model's; each tool call is one input of one session, decided by the core's policy and journalled before it runs.

- **Call ids.** A call with a `call_id` is answered once: the same id again gets the recorded answer without running it, and a dropped connection does not stop it. A call that a restart cut is reported, never run again.
- **Approvals.** A call that the policy marks `ask` waits until the owner approves it, on a page of the connector, with the password and an authenticator code; unanswered, it is refused. The wait comes out of the call's time.
- **Tasks.** KanbanOS and the Space create tasks over HTTP with a token of their own. Claude Duet takes one, makes its calls under it (journalled in the task's own session) and reports; the creator reads the report back.

## 14. Build, quality and merge gates

- **Bazel 9 (bzlmod)** builds the Rattle core, the executor and images. The Phoenix release is one sealed `mix release` action with vendored dependencies; finer-grained Elixir rules are trialled on a small app first.
- **Pinned everything:** toolchains, sources, images by digest, a committed lockfile.
- **Tests:** conformance transcripts run against the core with a scripted model; parity transcripts against Omega Prime's live loop with its external engine routing off; property and fuzz tests for the parser, edit matcher and protocol; fault injection (kill the core, host or guest at each journal boundary).
- **Proofs:** proved today is totality (no panic, every function ends) of the parser and protocol, the turn loop and the edit check. Call/result pairing, batch planning and path containment in the edit matcher are targets, checked only by tests. Unproved builds are labelled as such.
- **Merge rule:** work on a branch, open a pull request, merge to `main` only with every check green and a Muse review score of 5 out of 5. The score never replaces the tests.
- **Supply chain:** dependency licence check, secret scan, SBOM and build provenance.

## 15. Deployment

The whole HashiCorp set is used.

| Product | Use in Wanda |
|---|---|
| Nomad | Schedules host, guests and plugins (`docker` driver with the Kata runtime; no bridge networking on guest tasks) |
| Vault | Holds provider and plugin credentials; only the host reads them |
| Consul | Service discovery and health |
| Terraform | Nomad jobs, Vault policy, Consul configuration |
| Packer | Host and guest images |
| Vagrant | A local cluster that runs the same jobs |
| Boundary | Operator access |
| Waypoint | Release workflow |

Boundary Community Edition was archived in October 2026 and gets no security patches, and open-source Waypoint ended in 2023. Both are therefore pinned, kept off public networks and never the only way in: operator access also works over the private network with SSH, and releases also work as plain Nomad deployments.

The guest has no public address. A separate public address, where one is used, is a single variable used only by the service that must be reachable. Nothing is installed, exposed or changed on a server without the owner's approval.

## 16. Risks

| Risk | Answer |
|---|---|
| Boundary and Waypoint are unpatched | Private network only, pinned, replaceable |
| Asterinas fails on this CPU or workload | Phase 3 first; Linux guest by configuration |
| Rattle is unmaintained and needs AVX2 | Small core, pinned revision, language-neutral protocol, user-mode QEMU |
| Nomad with Kata and Asterinas is undocumented | Prove each link in Phase 10 |
| Five sources, one design drifts into five | One loop contract (section 5); every behaviour records its source and a test |
| Plugins were written for other hosts | One manifest, conformance suite, small upstream changes |

## 17. Open decisions for the owner

1. **Licence:** AGPL-3.0 (see [LICENSE](../LICENSE)).
2. **Omega Prime's other roles:** whether Wanda replaces its tool host or runs beside it.
3. **Host install:** permission to install Kata and Nomad on the server, which needs root.
