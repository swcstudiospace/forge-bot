# Backlog: the outstanding phases, in waves

One issue per outstanding phase of [ROADMAP.md](ROADMAP.md), each with its product requirements (PRD) and sub-issues, for the tracker. The roadmap stays the source of truth; this page adds the order in which phases can run and what each sub-issue must show.

## Waves

A wave holds the phases whose dependencies are all in earlier waves, so its phases can run side by side.

| Wave | Phases | Milestones | Waits on the owner |
|---|---|---|---|
| 1 | 2, 10 | v1.0, v2.0 | Session Provider source; install of Kata and Nomad |
| 2 | 11 | v2.0 | |
| 3 | 12, 18, 22 | v3.0, v4.0, v5.0 | What the Space may call |
| 4 | 13, 15, 19, 20 | v3.0, v4.0 | |
| 5 | 14, 16, 21 | v3.0, v4.0 | |
| 6 | 17 | v3.0 | |
| 7 | 23 | v5.0 | The cutover itself |
| 8 | 24 | v6.0 | Secrets in Vault; any install |
| 9 | 25 | v6.0 | |

Every issue is done only when its sub-issues are, its pull requests are merged with every check green and a Muse review of 5/5, and nothing was installed or exposed without the owner's approval.

## Wave 1

### Phase 2: Session Provider round trip

```text
PRD
Problem: Wanda has no real model. Nothing shows that a program outside Muse can get one reply
  through the Session Provider, and "Wanda drives" depends on a single-step request that is not
  known to exist (SPEC section 13.3).
Outcome: A recorded, repeatable way to send one prompt and receive its reply, and a decided loop mode.
Requirements: SPK-01
Depends on: phase 1 (done)
Acceptance:
  1. A program the owner controls receives the reply to a test prompt.
  2. Steps, limits, latency and usage charged are written down.
  3. The loop mode is decided from that evidence.
  4. The provider's source is under version control.
Out of scope: the adapter itself (phase 11).
Needs the owner: access to the provider's source on the Muse machine.
```

- [ ] 2.1 Read the provider's source and put it under version control. Shows: the repository and commit.
- [ ] 2.2 Write down its wire protocol: envelope, ordering, retries. Shows: a protocol page checked against the source.
- [ ] 2.3 One-prompt probe program with a scripted fake of the provider. Shows: a test against the fake.
- [ ] 2.4 Live round trip, with latency and usage recorded. Shows: the dated record.
- [ ] 2.5 Decide the loop mode and update SPEC sections 13 and 17. Shows: the decision row in PROJECT.md.

### Phase 10: Wanda's own machine

```text
PRD
Problem: Tool calls run on the server itself, so a command can do whatever the host's user can.
Outcome: Each session's tools run in a guest of its own with no network, scheduled by a
  single-node Nomad, with the guest kernel chosen by configuration.
Requirements: EXEC-03, EXEC-04
Depends on: phases 3 and 8 (done)
Acceptance:
  1. Two sessions cannot see each other's files or processes.
  2. Switching between the Asterinas and Linux guest kernels is a configuration change.
  3. A guest has no network unless granted.
Constraints: an Asterinas guest cannot create named pipes in the shared folder (03-01 summary).
Needs the owner: root for the install.
State: in pull request 13; the install as it now stands has not been run end to end.
```

- [ ] 10.1 Guest image and job definition, with a token that can only dispatch and attach. Shows: tests with a stand-in Nomad.
- [ ] 10.2 One guest per session in the host, ended with the session. Shows: two sessions that cannot see each other.
- [ ] 10.3 Install and uninstall that leave nothing behind. Shows: a clean install, uninstall and reinstall on the server.
- [ ] 10.4 Live check of both guest kernels through Nomad. Shows: the live test's output for each kernel.
- [ ] 10.5 Point the Claude connector's `work` access at guests. Shows: a command from the connector that runs in a guest.

## Wave 2

### Phase 11: Session Provider adapter

```text
PRD
Problem: Sessions run only with a scripted model.
Outcome: A task created from KanbanOS or the Space is done by Wanda on its own machine.
Requirements: SP-01, SP-02
Depends on: phases 2, 9 (done), 10
Interface:
  behaviour Wanda.SessionProvider
    open(session_ref, meta)         -> {:ok, provider_session}
    turn(provider_session, request) -> stream of delta | tool_calls | done | error
    cancel(provider_session, turn)
    resume(provider_session, after_seq)
  envelope: {v, type, session_id, turn_id, seq, idempotency_key, sent_at, payload}
Acceptance:
  1. A session created from KanbanOS or the Space completes a small coding task.
  2. Dropping the connection mid-turn resumes without a lost or doubled turn.
  3. The scripted fake adapter passes the same tests.
```

- [ ] 11.1 The behaviour and the scripted fake. Shows: the conformance tests pass on the fake.
- [ ] 11.2 Envelope with persist-before-acknowledge and idempotency keys. Shows: duplicate and reordered frames tests.
- [ ] 11.3 Provider adapter over the link, with resume. Shows: a test that drops the link mid-turn.
- [ ] 11.4 Sessions created from KanbanOS or the Space, reporting back. Shows: the live task.

## Wave 3

### Phase 12: Context and compaction

```text
PRD
Problem: The context grows without bound and a session past the model's window cannot go on.
Outcome: A byte-stable prompt prefix and a compaction ladder that keeps every call with its result.
Requirements: CTX-01, CTX-02
Depends on: phase 11
Ladder: drop old or useless result bodies -> prune -> summarise the middle -> deterministic fallback.
  It stops when a step makes no progress, cuts only between rounds and never touches the system row.
Acceptance:
  1. A session past the window continues and recovers an early detail by search.
  2. No compaction splits a call from its result.
```

- [ ] 12.1 Freeze the prefix for the session and test it byte for byte.
- [ ] 12.2 Compaction planning in the core, with a proof or property test for pairing.
- [ ] 12.3 `history_search` over the journal.
- [ ] 12.4 One recovery retry on a context overflow.

### Phase 18: Plugin harness

```text
PRD
Problem: Ultrathink, Core, Substrate, Swarm and Realm have no way to attach to Wanda.
Outcome: One manifest, one set of hook points, supervised transports and a conformance suite.
Requirements: PLG-01
Depends on: phase 11
Manifest: name, version, transports (port JSON lines | MCP | HTTP | Unix socket),
  tools with effect classes, hooks, failure policy per hook (open | closed), env var names.
Acceptance:
  1. A sample plugin adds a tool and a hook through its manifest.
  2. Killing it leaves the session running under its stated failure policy.
```

- [ ] 18.1 Manifest format and loader, refusing unknown fields.
- [ ] 18.2 Supervised transports with a circuit breaker and process-group kill.
- [ ] 18.3 Hook points in the session.
- [ ] 18.4 Conformance suite against a fake host, and the sample plugin.

### Phase 22: Space experience

```text
PRD
Problem: The Space cannot show or steer a Wanda session.
Outcome: A Phoenix API and Channels, a LiveView status page, and Space server actions that call Wanda.
Requirements: SP-03
Depends on: phases 2 and 11
Acceptance:
  1. The Space shows a running session's progress.
  2. An approval answered in the Space reaches the session and is checked on the server.
Needs the owner: what the Space may call (outside hosts, WebSocket, frames), tested in phase 2.
```

- [ ] 22.1 HTTP API with every event authorised on the server.
- [ ] 22.2 Channels for progress and output.
- [ ] 22.3 Status page: sessions, approvals, events.
- [ ] 22.4 Space server actions, with an approval round trip test.

## Wave 4

### Phase 13: Memory and skills

```text
PRD
Problem: Nothing learned in one session helps the next.
Outcome: Two small curated memory stores, search over past sessions, and skills loaded on demand.
Requirements: SKL-01, SKL-02
Depends on: phase 12
Acceptance:
  1. A skill is listed in the prompt and loaded in full on demand.
  2. An agent-written skill change can be rolled back.
Safety: read before write, per-skill lock, content scan, pinnable skills, content-addressed ledger.
```

- [ ] 13.1 Memory stores with hard size limits.
- [ ] 13.2 Full-text search over past sessions.
- [ ] 13.3 `skill_view` and the prompt listing.
- [ ] 13.4 `skill_manage` with lock, scan, ledger and single-edit rollback.

### Phase 15: Subagents and messaging

```text
PRD
Problem: One session cannot split work.
Outcome: Children as supervised sessions with their own core, journal and budget, talking by messages.
Requirements: AGT-01
Depends on: phase 12
Limits: 4 concurrent children, depth 2, only configurable downward.
Acceptance:
  1. A parent collects typed results from parallel children.
  2. A killed child is reported as failed, never as completed.
Note: a tool that starts a child must not be class read (plan 09-01).
```

- [ ] 15.1 `agent_spawn` and supervision under the parent.
- [ ] 15.2 Mailboxes and `agent_message`.
- [ ] 15.3 `yield` with an optional schema and `agent_collect`.
- [ ] 15.4 Park, revive, cancel; children stop before a restarted parent.

### Phase 19: Realm and Substrate

```text
PRD
Problem: Wanda has no sandbox backend or shared memory.
Outcome: Realm and Substrate work with Wanda under their own identity.
Requirements: PLG-02
Depends on: phase 18
Failure policy: Realm closed; Substrate open for events, closed for its memory gate.
Acceptance:
  1. A Wanda tool call runs through Realm and fails closed when Realm is down.
  2. Substrate records Wanda events attributed to Wanda.
```

- [ ] 19.1 A `wanda` host id in Realm and its checks for a virtual-machine backend.
- [ ] 19.2 Realm as a sandbox backend, with the down-means-refused test.
- [ ] 19.3 A `wanda` surface in Substrate and its client.

### Phase 20: Ultrathink

```text
PRD
Problem: Wanda starts work without planning.
Outcome: A plan made at prompt submit and delivered at the next turn boundary.
Requirements: PLG-03
Depends on: phase 18
Acceptance:
  1. A prompt produces a plan that reaches the session.
  2. A slow or failed planner does not block the turn.
```

- [ ] 20.1 A `wanda` host id in Ultrathink.
- [ ] 20.2 Port transport at `prompt.submit`.
- [ ] 20.3 Delivery at the turn boundary, with slow and failing planner tests.

## Wave 5

### Phase 14: Learning review and curator

```text
PRD
Problem: Corrections are lost after the session.
Outcome: A restricted review after a reply can patch a skill or memory entry; a curator ages unused ones.
Requirements: SKL-03
Depends on: phase 13
Acceptance:
  1. A correction from the operator results in a skill or memory patch.
  2. A new operator message cancels a running review.
```

- [ ] 14.1 Review fork with memory, skill and read-only tools only.
- [ ] 14.2 Cancel on the next operator message.
- [ ] 14.3 Curator: stale, then archived, never deleted, with outcomes recorded.

### Phase 16: Goals, schedules and autonomy

```text
PRD
Problem: Wanda cannot run for days without spinning or firing twice.
Outcome: Verified goals, schedules, inbox wake-ups and stall detection.
Requirements: AGT-02, AGT-03, AGT-04
Depends on: phase 15
Acceptance:
  1. A goal with a failing check does not complete, and the agent cannot edit the check.
  2. A crash around a schedule fires it once.
  3. A polling loop parks with a reason.
```

- [ ] 16.1 Goals with budgets and frozen check files.
- [ ] 16.2 Schedules that advance before dispatch.
- [ ] 16.3 Inbox with one coalesced wake-up.
- [ ] 16.4 Stall breaker and parking on quota or outage.

### Phase 21: Core and Swarm

```text
PRD
Problem: The delivery loop and role agents run only in other hosts.
Outcome: The GSD phase loop and Swarm roles run in Wanda sessions.
Requirements: PLG-04
Depends on: phases 15 and 18
Acceptance:
  1. A phase runs from plan to verification inside Wanda.
  2. Open owner questions appear in Wanda's question queue.
```

- [ ] 21.1 A Wanda worker for Core in place of `omp -p`.
- [ ] 21.2 Owner questions into the question queue.
- [ ] 21.3 A `wanda` runtime for Swarm.

## Wave 6

### Phase 17: Parity

```text
PRD
Problem: Nothing shows that Wanda behaves like Omega Prime's live loop.
Outcome: Parity transcripts that pass, with every deliberate difference named.
Requirements: AGT-05
Depends on: phase 16
Acceptance:
  1. Parity transcripts pass with Omega Prime's external engine routing off.
  2. Each deliberate difference names its reason.
```

- [ ] 17.1 Record transcripts from the pinned Omega Prime commit.
- [ ] 17.2 Runner that compares them with Wanda.
- [ ] 17.3 Differences list, each with a reason or a fix.

## Wave 7

### Phase 23: Cutover

```text
PRD
Problem: The Space still sends its work to Omega Prime.
Outcome: New work goes to Wanda, and switching back is tried and works.
Requirements: SP-04
Depends on: phases 17 and 22
Acceptance:
  1. New work goes to Wanda.
  2. Switching back is tried and works.
Needs the owner: the cutover is the owner's step.
```

- [ ] 23.1 A single switch that routes new work, and its way back.
- [ ] 23.2 Rehearse both directions.
- [ ] 23.3 Cut over, with the owner's approval.

## Wave 8

### Phase 24: HashiCorp deployment

```text
PRD
Problem: The system is installed by hand.
Outcome: A clean server reaches a running Wanda from the repository and Vault.
Requirements: OPS-01, OPS-02, OPS-03
Depends on: phase 23
Acceptance:
  1. A clean server reaches a running Wanda from the repository and Vault.
  2. No secret is in the repository or a guest.
  3. A local Vagrant cluster runs the same jobs.
Constraints: Boundary and Waypoint are unmaintained: pinned, private, never the only way in.
```

- [ ] 24.1 Nomad jobs, Vault policy and Consul configuration from Terraform.
- [ ] 24.2 Host and guest images with Packer, referenced by digest.
- [ ] 24.3 Vagrant cluster.
- [ ] 24.4 Boundary access and Waypoint releases, each with a path without them.
- [ ] 24.5 Move the Claude connector into the same jobs.

## Wave 9

### Phase 25: Hardening

```text
PRD
Problem: Nothing shows that Wanda keeps its promise over days of faults.
Outcome: A soak with injected faults and a release with evidence.
Requirements: QLT-01, QLT-02
Depends on: phase 24
Acceptance:
  1. A multi-day soak with injected faults loses and repeats nothing.
  2. A release has an SBOM, provenance and a closed security review.
```

- [ ] 25.1 Fault injection at each journal boundary, host and guest.
- [ ] 25.2 Multi-day soak.
- [ ] 25.3 Security review, SBOM and provenance.
