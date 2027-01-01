# W2 Receipt — Cognitive Nexus pilot (Forge × ICP programme)

Date: 2026-12-24 (AEDT). Host: Texas (baremetal-jxyc). All commands run on
Texas unless noted; exit codes observed directly.

## Pinned source

- `ldclabs/anda-db` cloned to `~/src/repos/anda-db` @
  `7666ff2a92c73219e51040a52b08a5888cc0c587` (2026-12-23).
  Versions: anda_db 0.15.0, anda_kip 0.16.3, anda_cognitive_nexus 0.17.0,
  server package 0.15.0.
- NOT used: the pre-existing `~/.cargo/bin/anda_cognitive_nexus_server`
  0.11.0 binary — built from an unpinned local path, unknown provenance.

## Builds

- `cargo build --release -p anda_cognitive_nexus_server` →
  NEXUS_BUILD_EXIT=0 (6m 47s). Binary:
  `~/src/repos/anda-db/target/release/anda-cognitive-nexus-server`.
- `forge-nexus-host` (in Forge repo, `nexus-host/`) → HOST_BUILD_EXIT=0
  (final build 53.56s after the TMPDIR fix below).

## Blocks hit and fixed in-wave

1. **Storage mismatch.** Host bootstrap failed with
   `NotImplemented: put_opts with mode PutMode::Update` from a plain
   LocalFileSystem. Root cause (server main.rs): the server wraps local
   storage in `anda_object_store::MetaStore` (MetaStoreBuilder, capacity
   100_000, fsync) and uses DBConfig name "anda_db" + a specific
   StorageConfig. Fix: `forge-nexus-host connect()` mirrors the server
   exactly. Bootstrap then passed.
2. **/tmp inode exhaustion** (Texas tmpfs ~99% inodes): linker died with
   "Cannot create temporary file in /tmp". Fix: TMPDIR redirected to
   `~/forge-icp-stage/tmp` for builds.
3. **Binding class.** Bindings created with a default (empty)
   `binding_class` made the governance gate treat Forge's own assertions
   as attributed speech about a stranger
   (`record_attributed_assertion` required). Fix: bindings now created
   with binding_class "self", assurance "verified" (the pattern in
   anda-db's own governance tests).
4. **Parameter endpoint form.** `by: :actor` with a plain string
   parameter resolves as a Literal endpoint and matches no binding.
   Parameters must be `{"id": "C-1"}` objects (Local endpoints).
5. **Evidence timestamp format**: `observed_at` requires
   `YYYY-MM-DDTHH:mm:ss.SSSZ` (millis).

## Bootstrap (clean pass, run-pilot.sh)

- Schema packages COGNITIVE_MEMORY + GENERAL_DOMAIN installed+activated
  in `kip:space:default`. BOOTSTRAP_EXIT=0.
- Principals ensured: `kip:principal:forge` (agent), `kip:principal:cosmo`
  (agent), `kip:principal:ove` (human) — D5 estate-wide from the start.
- Grants (by system): 9 actions each — discover, read, search, project,
  read_history, create, assert, retract_own, supersede_own.
- Actor Concepts: forge=C-1 (Organization), cosmo=C-2 (Organization),
  ove=C-3 (Person). Bindings 1–3 created, BIND_EXIT=0 each.

## Taxonomy + seed

- Draft predicates DEFINED (draft vocabulary, schema env v2–v6):
  must_satisfy, classified_as, has_gate_state, runs_on, lacks_capability.
- Class Concepts (Topic): codebase invariant=C-4, recurring defect
  pattern=C-5, repo convention=C-6, tooling fact=C-7, gate state=C-8.
- Assertions (all as Forge under its self-binding; each with Evidence):
  1. canonical_order (Cosmo trading data layer) must_satisfy total order
     — evidence: Forge review of Cosmo PR #246, 2026-12-24 (major
     finding, 2/5). Confidence 0.95. Classified: codebase invariant.
  2. branch protection on substrate main has_gate_state absent —
     evidence: Delta Forge gate proof 2026-12-24. Confidence 0.9.
     Classified: gate state.
  3. Texas estate CPU (Xeon E5-2697 v2) lacks_capability AVX2 —
     evidence: estate verification 2026-12-24. Confidence 0.99.
     Classified: tooling fact.
  4. Forge review leg runs_on GitHub-hosted runners — evidence: Delta
     Forge W5 gate proof 2026-12-24. Confidence 0.95.
     Classified: tooling fact.
- Classes with no seed assertion yet: recurring defect pattern, repo
  convention — taxonomy present, no real evidence existed to seed them
  honestly at pilot time. They fill as reviews recur.

## Server + recall harness

- Pilot server running on Texas: `anda-cognitive-nexus-server local
  --db ~/forge-icp-nexus/db`, ADDR 127.0.0.1:8094, API key in
  `~/forge-icp-nexus/api-key.txt` (0600, value never echoed).
- DESCRIBE PRIMER over HTTP: contents concept=16, proposition=8,
  assertion=8, evidence=4 — matches the seed exactly.
- recall_harness.py → HARNESS_EXIT=0, VERDICT PASS:
  - RECALL OFF: 0 surfaced (no memory consulted).
  - RECALL ON: targeted structural query surfaces proposition P-1
    (canonical_order must_satisfy); assertion count = 8.
  - Honest miss: keyword `SEARCH PROPOSITION "canonical_order"`
    returned [] — keyword search does not match this content;
    structural recall is the working path for the pilot.

## Relationship to Substrate's Anda sidecars (recorded per main-seat note, 2026-12-24 23:53 AEDT)

Substrate already runs the Anda stack as sidecars on Texas:
`substrate-anda-nexus.service` (Cognitive Nexus KIP server,
anda-db@27d4e16b pinned build, 127.0.0.1:8093, db
/var/lib/substrate/anda/nexus-db) and `substrate-anda-brain.service`
(anda-brain@75a71f9, BYOK via anda-llm-bridge) — both active/running,
verified live this wave.

**This pilot is a SEPARATE instance by design**, not a reuse of
Substrate's sidecar: (a) different pinned version (Nexus 0.17.0 from
anda-db@7666ff2 vs the sidecar's 27d4e16b build); (b) Forge's reviewer
memory is Forge's store — its principals, grants and D5 estate-wide
governance are this programme's to design and audit, and Substrate's
operational memory must not be writable by reviewer tooling (and vice
versa); (c) the design note's three-stores doctrine (attestation
canister / Nexus / Cosmo Databend) keeps failure and trust domains
apart. Reuse candidate noted for WZ evaluation: if the pilot proves
the pattern, consolidation onto one estate Nexus deployment (with
space-level separation) is an owner-visible option — not assumed.

## PR state at wave close

- W1 PR swcstudiospace/forge-bot#14 still OPEN: CI runs for the branch
  were repeatedly cancelled (runs at 13:02Z and 13:10Z cancelled; the
  13:17Z CI + Claude Review runs in flight at receipt time). Plan check
  failure in run 51586788744 was a downstream consequence of the Bazel
  job's cancellation (BAZEL_RESULT: cancelled), not a test failure.
  W1's tracked-item tick remains held on merge, per estate discipline;
  PR-stall escalation continues (see state file).
- W2 code is committed on branch `feat/forge-icp-nexus-pilot` (stacked
  on the W1 spike branch) — see W2-NEXUS-PILOT.md.
