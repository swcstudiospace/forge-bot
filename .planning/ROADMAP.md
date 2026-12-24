# Roadmap: Forge

## Overview

Forge starts as a walking skeleton with its two biggest unknowns tested first: can Muse be asked for work through the Session Provider, and does an Asterinas guest run on this server. It then runs a first real session, takes on the full merged agent logic, hosts the owner's plugins, takes over the Omega Prime Space, and is hardened on a Nomad cluster.

## Milestones

- 📋 **v1.0 Walking skeleton** - Phases 1-7 (planned)
- 📋 **v2.0 First real session** - Phases 8-11 (planned)
- 📋 **v3.0 Full agent logic** - Phases 12-17 (planned)
- 📋 **v4.0 Plugins** - Phases 18-21 (planned)
- 📋 **v5.0 Space and cutover** - Phases 22-23 (planned)
- 📋 **v6.0 Cluster and forever** - Phases 24-25 (planned)

## Phases

- [x] **Phase 1: Repository, Bazel and merge gates** - A repo where nothing merges unchecked
- [ ] **Phase 2: Session Provider round trip** - Prove one prompt and reply through Muse
- [ ] **Phase 3: Asterinas guest boot** - Prove the guest on this server
- [x] **Phase 4: Core protocol** - Framed port protocol and total JSON parser in Rattle
- [x] **Phase 5: Turn state machine** - The merged loop and its invariants
- [x] **Phase 6: OTP host and journal** - Sessions, supervision, durable queues
- [x] **Phase 7: Guest executor and end to end** - One scripted session runs tools and survives kills
- [x] **Phase 8: Coding tools** - Files, edits, search, shell and jobs
- [x] **Phase 9: Policy and approvals** - Effect classes, plan mode, questions
- [ ] **Phase 10: Forge's own machine** - Kata guest per session under Nomad
- [ ] **Phase 11: Session Provider adapter** - First real task from KanbanOS or the Space
- [ ] **Phase 12: Context and compaction** - Sessions longer than the window
- [ ] **Phase 13: Memory and skills** - Curated memory, session search, safe skills
- [ ] **Phase 14: Learning review and curator** - Forge improves its skills
- [ ] **Phase 15: Subagents and messaging** - Supervised children
- [ ] **Phase 16: Goals, schedules and autonomy** - Runs for days without spinning
- [ ] **Phase 17: Parity** - Behaviour checked against Omega Prime
- [ ] **Phase 18: Plugin harness** - One contract and a conformance suite
- [ ] **Phase 19: Realm and Substrate** - Sandbox and shared memory attached
- [ ] **Phase 20: Ultrathink** - Planning before work
- [ ] **Phase 21: Core and Swarm** - Delivery loop and role agents
- [ ] **Phase 22: Space experience** - Phoenix API, status page, React hookup
- [ ] **Phase 23: Cutover** - Forge replaces Omega Prime in the Space
- [ ] **Phase 24: HashiCorp deployment** - Nomad, Vault, Consul, Terraform, Packer, Vagrant, Boundary, Waypoint
- [ ] **Phase 25: Hardening** - Chaos, soak, security, SBOM

## Phase Details

### 📋 v1.0 Walking skeleton (Planned)

**Milestone Goal:** A scripted session runs tools end to end and survives being killed, and both risk spikes have an answer.

#### Phase 1: Repository, Bazel and merge gates
**Goal**: A Bazel workspace with CI, review gate, pinned sources and a conformance test harness
**Depends on**: Nothing (first phase)
**Requirements**: [FND-01, FND-02, FND-03]
**Success Criteria** (what must be TRUE):
  1. `bazel test //...` passes on a clean checkout with the lockfile enforced
  2. A Rattle test binary and an Elixir test run through Bazel on the server
  3. A pull request with a failing check or a score under 5/5 does not merge
**Plans**: 1 plan (01-01), merged as #2

#### Phase 2: Session Provider round trip
**Goal**: A recorded, repeatable way for a program to get one Muse reply through the Session Provider or the Space
**Depends on**: Phase 1
**Requirements**: [SPK-01]
**Success Criteria** (what must be TRUE):
  1. The reply to a test prompt is received by a program outside Muse
  2. The steps, limits, latency and usage charged are written down
  3. The loop mode ("Forge drives" or "Muse drives") is decided from that evidence
  4. The provider's source is under version control
**Plans**: TBD
**Needs from owner**: access to the provider's source on the Muse machine

#### Phase 3: Asterinas guest boot
**Goal**: Evidence whether an Asterinas Kata guest works on this server
**Depends on**: Phase 1
**Requirements**: [SPK-02]
**Success Criteria** (what must be TRUE):
  1. A pinned Asterinas Kata release boots and runs shell, Git and Python, or the failure is recorded
  2. The same test passes with the Linux guest kernel
  3. Start, stop, exec and two guests at once are tried and recorded
**Plans**: TBD
**Needs from owner**: permission to install Kata on the server

#### Phase 4: Core protocol
**Goal**: The Rattle core reads and writes versioned frames
**Depends on**: Phase 1
**Requirements**: [CORE-01]
**Success Criteria** (what must be TRUE):
  1. A port echo of 1 MB frames works from Elixir
  2. Fuzzing the parser finds no panic, and its totality is stated as a proof or listed as unproved
**Plans**: 1 plan (04-01), merged as #3

#### Phase 5: Turn state machine
**Goal**: The merged turn loop as a pure function of events
**Depends on**: Phase 4
**Requirements**: [CORE-02, CORE-03, CORE-04]
**Success Criteria** (what must be TRUE):
  1. Each invariant in SPEC section 5.2 has a passing conformance transcript
  2. Replaying a recorded event log reproduces the same effects
  3. Every turn ends with one reason from the closed set
**Plans**: TBD

#### Phase 6: OTP host and journal
**Goal**: Supervised sessions with a write-ahead journal and input lanes
**Depends on**: Phase 5
**Requirements**: [HOST-01, HOST-02, HOST-03, HOST-04]
**Success Criteria** (what must be TRUE):
  1. Killing the core or host at each journal boundary loses no input and repeats no tool
  2. A crash loop is given up and stays down after a restart
  3. Queued steering and follow-ups are delivered after a restart
**Plans**: 1 plan (06-01)

#### Phase 7: Guest executor and end to end
**Goal**: The executor protocol on a Linux stand-in, and one session from prompt to result
**Depends on**: Phase 6
**Requirements**: [EXEC-01, EXEC-02]
**Success Criteria** (what must be TRUE):
  1. A scripted model drives read, edit and shell and gets one result per call
  2. Path escape attempts, including links, are refused
  3. Output streams while a command runs
**Plans**: 1 plan (07-01)

### 📋 v2.0 First real session (Planned)

**Milestone Goal:** A task sent from KanbanOS or the Space is done by Forge on its own machine.

#### Phase 8: Coding tools
**Goal**: The first tool roster
**Depends on**: Phase 7
**Requirements**: [TOOL-01, TOOL-02, TOOL-03]
**Success Criteria** (what must be TRUE):
  1. Forge can read, search and edit a repository in the guest
  2. A stale or unseen-line edit is rejected with a clear error
  3. A timed-out command leaves no process behind
**Plans**: 1 plan (08-01)

#### Phase 9: Policy and approvals
**Goal**: Effect classes, deny and ask defaults, plan mode, operator questions
**Depends on**: Phase 8
**Requirements**: [TOOL-04, TOOL-05]
**Success Criteria** (what must be TRUE):
  1. An external action is refused without approval, and also when the policy cannot be read
  2. Plan mode cannot write, execute or delegate writes
**Plans**: 1 plan (09-01)

#### Phase 10: Forge's own machine
**Goal**: A guest per session, scheduled by a single-node Nomad
**Depends on**: Phase 3, Phase 8
**Requirements**: [EXEC-03, EXEC-04]
**Success Criteria** (what must be TRUE):
  1. Two sessions cannot see each other's files or processes
  2. Switching the guest kernel is a configuration change
  3. A guest has no network unless granted
**Plans**: TBD
**Needs from owner**: permission to install Nomad and to use the separate IP address if it is wanted here

#### Phase 11: Session Provider adapter
**Goal**: Real model work through the Muse path, behind `Forge.SessionProvider`
**Depends on**: Phase 2, Phase 9, Phase 10
**Requirements**: [SP-01, SP-02]
**Success Criteria** (what must be TRUE):
  1. A session created from KanbanOS or the Space completes a small coding task
  2. Dropping the connection mid-turn resumes without a lost or doubled turn
  3. The scripted fake adapter passes the same tests
**Plans**: TBD

### 📋 v3.0 Full agent logic (Planned)

**Milestone Goal:** The merged behaviours of all five sources.

#### Phase 12: Context and compaction
**Goal**: Stable prefix and the compaction ladder
**Depends on**: Phase 11
**Requirements**: [CTX-01, CTX-02]
**Success Criteria** (what must be TRUE):
  1. A session past the window continues and can recover an early detail by search
  2. No compaction splits a call from its result
**Plans**: TBD

#### Phase 13: Memory and skills
**Goal**: Curated memory, session search, skill loading and safe writes
**Depends on**: Phase 12
**Requirements**: [SKL-01, SKL-02]
**Success Criteria** (what must be TRUE):
  1. A skill is listed in the prompt and loaded in full on demand
  2. An agent-written skill change can be rolled back
**Plans**: TBD

#### Phase 14: Learning review and curator
**Goal**: Post-turn review and deterministic ageing, with outcome recording
**Depends on**: Phase 13
**Requirements**: [SKL-03]
**Success Criteria** (what must be TRUE):
  1. A correction from the operator results in a skill or memory patch
  2. A new operator message cancels a running review
**Plans**: TBD

#### Phase 15: Subagents and messaging
**Goal**: Children as supervised sessions with mailboxes and budgets
**Depends on**: Phase 12
**Requirements**: [AGT-01]
**Success Criteria** (what must be TRUE):
  1. A parent collects typed results from parallel children
  2. A killed child is reported as failed
**Plans**: TBD

#### Phase 16: Goals, schedules and autonomy
**Goal**: Verified goals, schedules, inbox wake-ups and stall detection
**Depends on**: Phase 15
**Requirements**: [AGT-02, AGT-03, AGT-04]
**Success Criteria** (what must be TRUE):
  1. A goal with a failing check does not complete
  2. A crash around a schedule fires it once
  3. A polling loop parks with a reason
**Plans**: TBD

#### Phase 17: Parity
**Goal**: Behaviour compared with Omega Prime's live loop, differences listed
**Depends on**: Phase 16
**Requirements**: [AGT-05]
**Success Criteria** (what must be TRUE):
  1. Parity transcripts pass with Omega Prime's external engine routing off
  2. Each deliberate difference names its reason
**Plans**: TBD

### 📋 v4.0 Plugins (Planned)

**Milestone Goal:** Ultrathink, Core, Substrate, Swarm and Realm work with Forge.

#### Phase 18: Plugin harness
**Goal**: Manifest, hook points, supervised transports, conformance suite
**Depends on**: Phase 11
**Requirements**: [PLG-01]
**Success Criteria** (what must be TRUE):
  1. A sample plugin adds a tool and a hook through its manifest
  2. Killing it leaves the session running under its stated failure policy
**Plans**: TBD

#### Phase 19: Realm and Substrate
**Goal**: Sandbox backend and shared memory under a `forge` identity
**Depends on**: Phase 18
**Requirements**: [PLG-02]
**Success Criteria** (what must be TRUE):
  1. A Forge tool call runs through Realm and fails closed when Realm is down
  2. Substrate records Forge events attributed to Forge
**Plans**: TBD

#### Phase 20: Ultrathink
**Goal**: Plans injected at the next turn boundary
**Depends on**: Phase 18
**Requirements**: [PLG-03]
**Success Criteria** (what must be TRUE):
  1. A prompt produces a plan that reaches the session
  2. A slow or failed planner does not block the turn
**Plans**: TBD

#### Phase 21: Core and Swarm
**Goal**: GSD phase loop and role agents run in Forge sessions
**Depends on**: Phase 15, Phase 18
**Requirements**: [PLG-04]
**Success Criteria** (what must be TRUE):
  1. A phase runs from plan to verification inside Forge
  2. Open owner questions appear in Forge's question queue
**Plans**: TBD

### 📋 v5.0 Space and cutover (Planned)

**Milestone Goal:** Forge is the bot behind the Omega Prime Space.

#### Phase 22: Space experience
**Goal**: Phoenix API and Channels, LiveView status page, React server actions calling Forge
**Depends on**: Phase 2, Phase 11
**Requirements**: [SP-03]
**Success Criteria** (what must be TRUE):
  1. The Space shows a running session's progress
  2. An approval answered in the Space reaches the session and is checked on the server
**Plans**: TBD

#### Phase 23: Cutover
**Goal**: The Space's work moves from Omega Prime to Forge, reversibly
**Depends on**: Phase 17, Phase 22
**Requirements**: [SP-04]
**Success Criteria** (what must be TRUE):
  1. New work goes to Forge
  2. Switching back is tried and works
**Plans**: TBD

### 📋 v6.0 Cluster and forever (Planned)

**Milestone Goal:** Forge runs on the Nomad cluster, unattended.

#### Phase 24: HashiCorp deployment
**Goal**: The HashiCorp tools manage the whole system
**Depends on**: Phase 23
**Requirements**: [OPS-01, OPS-02, OPS-03]
**Success Criteria** (what must be TRUE):
  1. A clean server reaches a running Forge from the repository and Vault
  2. No secret is in the repository or a guest
  3. A local Vagrant cluster runs the same jobs
**Plans**: TBD

#### Phase 25: Hardening
**Goal**: Fault injection, soak, security review, release evidence
**Depends on**: Phase 24
**Requirements**: [QLT-01, QLT-02]
**Success Criteria** (what must be TRUE):
  1. A multi-day soak with injected faults loses and repeats nothing
  2. A release has an SBOM, provenance and a closed security review
**Plans**: TBD

## Progress

| Phase | Milestone | Plans Complete | Status | Completed |
|-------|-----------|----------------|--------|-----------|
| 1. Repository, Bazel and merge gates | v1.0 | 1/1 | Complete | 2026-12-23 |
| 2. Session Provider round trip | v1.0 | 0/TBD | Not started | - |
| 3. Asterinas guest boot | v1.0 | 0/TBD | Not started | - |
| 4. Core protocol | v1.0 | 1/1 | Complete | 2026-12-23 |
| 5. Turn state machine | v1.0 | 1/1 | Complete | 2026-12-24 |
| 6. OTP host and journal | v1.0 | 1/1 | Complete | 2026-12-24 |
| 7. Guest executor and end to end | v1.0 | 1/1 | Complete | 2026-12-24 |
| 8. Coding tools | v2.0 | 1/1 | Complete | 2026-12-24 |
| 9. Policy and approvals | v2.0 | 1/1 | Complete | 2026-12-24 |
| 10. Forge's own machine | v2.0 | 0/TBD | Not started | - |
| 11. Session Provider adapter | v2.0 | 0/TBD | Not started | - |
| 12. Context and compaction | v3.0 | 0/TBD | Not started | - |
| 13. Memory and skills | v3.0 | 0/TBD | Not started | - |
| 14. Learning review and curator | v3.0 | 0/TBD | Not started | - |
| 15. Subagents and messaging | v3.0 | 0/TBD | Not started | - |
| 16. Goals, schedules and autonomy | v3.0 | 0/TBD | Not started | - |
| 17. Parity | v3.0 | 0/TBD | Not started | - |
| 18. Plugin harness | v4.0 | 0/TBD | Not started | - |
| 19. Realm and Substrate | v4.0 | 0/TBD | Not started | - |
| 20. Ultrathink | v4.0 | 0/TBD | Not started | - |
| 21. Core and Swarm | v4.0 | 0/TBD | Not started | - |
| 22. Space experience | v5.0 | 0/TBD | Not started | - |
| 23. Cutover | v5.0 | 0/TBD | Not started | - |
| 24. HashiCorp deployment | v6.0 | 0/TBD | Not started | - |
| 25. Hardening | v6.0 | 0/TBD | Not started | - |
