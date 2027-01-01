# W2 — Cognitive Nexus pilot (Forge × ICP programme)

Status: LANDED 2026-12-24 (exit proof: pilot Nexus live on Texas,
taxonomy seeded with evidence-backed assertions, principals + grants
per D5, recall on/off harness PASS — see W2-RECEIPT.md).

## What was built

- `nexus-host/` — `forge-nexus-host`, the pilot host program (governance
  is host-API-only in KIP 2.0): bootstrap (schema packages, principals,
  grants), bind (principal → actor Concept, class=self), probe (one KIP
  statement under a named principal, with :parameter bindings).
  Its `connect()` mirrors the anda-cognitive-nexus-server storage stack
  (MetaStore-wrapped LocalFileSystem) exactly — see receipt, block 1.
- `nexus-host/kip/` — every statement the pilot ran: actor Concepts,
  taxonomy classes, DEFINE predicates, seed assertions + params.
- `nexus-host/recall_harness.py` — recall-on/recall-off measurement.
- `nexus-host/run-pilot.sh` — one clean bring-up pass (wipe → bootstrap
  → actors → binds → classes → predicates → seeds).

## Design decisions recorded

- Pinned source: ldclabs/anda-db @ 7666ff2 (Nexus 0.17.0). The
  pre-existing unpinned 0.11.0 binary on Texas was not used.
- Pilot DB: `~/forge-icp-nexus/db` (outside any repo). Pilot server:
  127.0.0.1:8094 (Substrate's sidecar Nexus holds 8093).
- Separate instance from Substrate's Anda sidecars BY DESIGN — full
  reasoning in W2-RECEIPT.md ("Relationship to Substrate's Anda
  sidecars"). Consolidation is a WZ evaluation question, not assumed.
- Assertions only where real evidence exists; two taxonomy classes
  (recurring defect pattern, repo convention) intentionally unseeded.
- Keyword SEARCH recall missed; structural FIND recall works. The
  Forge integration wave (W4) should use structural queries keyed on
  subject concepts until search indexing is understood.

## Next (W3)

Mainnet attestation deployment prep: controller = Ove's principal
(D3), cycles budget per the design note; the funding transfer is Ove's
act — prepare everything, stop at that single switch.
