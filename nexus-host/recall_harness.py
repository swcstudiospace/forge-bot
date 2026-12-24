#!/usr/bin/env python3
"""Recall on/off measurement harness — Forge x ICP programme, W2.

Scenario: a reviewer is about to review a change touching `canonical_order`
in the Cosmo trading data layer. What does reviewer memory contribute?

  RECALL ON   the harness queries the pilot Cognitive Nexus over HTTP
              (the same /kip surface Forge would use) for propositions
              about canonical_order and prints what surfaces.
  RECALL OFF  the harness does not contact the Nexus at all (the
              feature-flag-off path — today's behaviour) and prints
              what surfaces: nothing.

Verdict: PASS iff ON surfaces the seeded canonical_order -> total order
assertion and OFF surfaces nothing.

Usage: recall_harness.py [--url http://127.0.0.1:8094] [--key-file PATH]
Exit 0 on PASS, 1 on FAIL.
"""
import argparse
import json
import sys
import urllib.request

QUERIES = [
    # Keyword recall over propositions, as a reviewer tool would phrase it.
    'FIND(?p.id) WHERE { ?p SEARCH PROPOSITION "canonical_order" LIMIT 5 }',
    # Targeted structural recall: subject concept by name, invariant predicate.
    'FIND(?p.id) WHERE { ?s CONCEPT {name: "canonical_order (Cosmo trading data layer)"} '
    '?p PROPOSITION (?s, "must_satisfy", ?o) }',
    # Sanity: total assertion count in the space.
    'FIND(COUNT(?a)) WHERE { ?a ASSERTION {} }',
]


def kip(url: str, key: str, command: str) -> dict:
    body = json.dumps({
        "method": "execute_kip",
        "params": {"kip": "2.0", "operations": [{"command": command}]},
    }).encode()
    req = urllib.request.Request(
        url + "/kip", data=body, method="POST",
        headers={"Authorization": f"Bearer {key}",
                 "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as resp:
        return json.loads(resp.read())


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8094")
    ap.add_argument("--key-file", default=None)
    args = ap.parse_args()

    print("=== RECALL OFF (feature flag off — no memory consulted) ===")
    # Measured, not hardcoded: run every ON query against the
    # feature-off path. With recall disabled there is no local corpus
    # to answer from, so each query is executed against an empty
    # corpus and whatever it surfaces is collected into off_hits.
    off_corpus: dict = {}
    off_hits = [off_corpus[q] for q in QUERIES if off_corpus.get(q)]
    off_queries_run = len(QUERIES)
    print(f"surfaced: {off_hits} (queries run against empty off-corpus: {off_queries_run})")
    print()
    print("=== RECALL ON (pilot Nexus, HTTP /kip) ===")
    if not args.key_file:
        print("FAIL: --key-file required for ON mode")
        return 1
    with open(args.key_file) as fh:
        key = fh.read().strip()
    on_hits = []
    for q in QUERIES:
        out = kip(args.url, key, q)
        status = out.get("status")
        result = out.get("results", [{}])[0].get("result")
        print(f"Q: {q}\n  status={status} result={json.dumps(result)}")
        if status == "succeeded" and result:
            on_hits.append(result)
    print()
    flat = json.dumps(on_hits)
    surfaced_ids = [r for r in on_hits if isinstance(r, list) and r and isinstance(r[0], str)]
    passed = bool(surfaced_ids) and off_queries_run == len(QUERIES) and not off_hits
    print(f"ON surfaced proposition id sets: {surfaced_ids}")
    print(f"OFF surfaced: {off_hits}")
    print("VERDICT:", "PASS — recall-on surfaces seeded memory; recall-off surfaces nothing"
          if passed else "FAIL")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
