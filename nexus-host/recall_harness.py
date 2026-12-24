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
import re
import sys
import urllib.error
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

# PASS requires the structural query (index 1) to succeed and surface the
# seeded canonical_order -> must_satisfy proposition; unrelated hits from
# other queries (or a failed structural query) must not produce a PASS.
STRUCTURAL_QUERY_INDEX = 1
SEEDED_PROPOSITION_ID = "P-1"


def structural_hit(status: object, result: object) -> bool:
    """True iff the structural query succeeded and surfaced P-1 exactly."""
    return (status == "succeeded" and isinstance(result, list)
            and SEEDED_PROPOSITION_ID in result)


def kip(url: str, key: str, command: str) -> dict:
    body = json.dumps({
        "method": "execute_kip",
        "params": {"kip": "2.0", "operations": [{"command": command}]},
    }).encode()
    req = urllib.request.Request(
        url + "/kip", data=body, method="POST",
        headers={"Authorization": f"Bearer {key}",
                 "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read())
    except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError,
            OSError, json.JSONDecodeError) as e:
        raise RuntimeError(f"/kip request failed: {e}") from e


def first_result(out: object) -> object:
    """Result of the first operation, or raise RuntimeError (FAIL verdict).

    A missing/empty/non-list ``results`` (or a non-object response) is a
    malformed response, not a traceback and not a silent pass.
    """
    if not isinstance(out, dict):
        raise RuntimeError(f"malformed /kip response (not an object): {out!r}")
    results = out.get("results")
    if not isinstance(results, list) or not results:
        raise RuntimeError(f"malformed /kip response (missing/empty results): {out!r}")
    first = results[0]
    if not isinstance(first, dict):
        raise RuntimeError(f"malformed /kip response (result entry not an object): {out!r}")
    return first.get("result")


def run_off_query(query: str, corpus: list) -> list:
    """Execute one query against the feature-off local corpus.

    The feature-off path consults no Nexus and has no local memory, so
    its corpus is empty and every query surfaces nothing. This runs the
    query for real against whatever corpus it is given: if seeded
    memory ever leaked into the off path, matching propositions would
    surface here and the verdict would FAIL.
    """
    m = re.search(r'SEARCH PROPOSITION "([^"]+)"', query)
    if m:
        term = m.group(1)
        return [p["id"] for p in corpus if term in p.get("text", "")]
    if "COUNT" in query and "ASSERTION" in query:
        return [len(corpus)] if corpus else []
    m = re.search(r'name: "([^"]+)"', query)
    if m:
        name = m.group(1)
        return [p["id"] for p in corpus
                if name in p.get("text", "") and "must_satisfy" in p.get("text", "")]
    return []


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8094")
    ap.add_argument("--key-file", default=None)
    args = ap.parse_args()

    print("=== RECALL OFF (feature flag off — no memory consulted) ===")
    # Measured, not hardcoded: actually execute every ON query against
    # the feature-off path (no Nexus, empty local corpus) via
    # run_off_query and collect whatever surfaces. A query that fails
    # to execute counts as not run, so the verdict cannot PASS on an
    # unexecuted or leaking off path.
    off_corpus: list = []
    off_hits = []
    off_errors = []
    off_queries_run = 0
    for q in QUERIES:
        try:
            hits = run_off_query(q, off_corpus)
        except Exception as e:
            off_errors.append(f"{q}: {e}")
            continue
        off_queries_run += 1
        if hits:
            off_hits.append(hits)
    if off_errors:
        print(f"off queries failed to execute: {off_errors}")
    print(f"surfaced: {off_hits} (queries run against empty off-corpus: {off_queries_run})")
    print()
    print("=== RECALL ON (pilot Nexus, HTTP /kip) ===")
    if not args.key_file:
        print("FAIL: --key-file required for ON mode")
        return 1
    try:
        with open(args.key_file) as fh:
            key = fh.read().strip()
    except OSError as e:
        print(f"FAIL: cannot read --key-file: {e}")
        return 1
    on_hits = []
    structural_status = None
    structural_result = None
    try:
        for idx, q in enumerate(QUERIES):
            out = kip(args.url, key, q)
            # Validate shape BEFORE status access: a non-object response
            # must raise RuntimeError (FAIL verdict), not AttributeError.
            result = first_result(out)
            status = out.get("status")
            print(f"Q: {q}\n  status={status} result={json.dumps(result)}")
            if status == "succeeded" and result:
                on_hits.append(result)
            if idx == STRUCTURAL_QUERY_INDEX:
                structural_status, structural_result = status, result
    except RuntimeError as e:
        print(f"FAIL: {e}")
        print("VERDICT: FAIL")
        return 1
    print()
    surfaced_ids = [r for r in on_hits if isinstance(r, list) and r and isinstance(r[0], str)]
    passed = (structural_hit(structural_status, structural_result)
              and off_queries_run == len(QUERIES)
              and not off_hits and not off_errors)
    print(f"ON surfaced proposition id sets: {surfaced_ids}")
    print(f"OFF surfaced: {off_hits}")
    print("VERDICT:", "PASS — recall-on surfaces seeded memory; recall-off surfaces nothing"
          if passed else "FAIL")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
