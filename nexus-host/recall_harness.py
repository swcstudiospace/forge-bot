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
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path
from urllib.parse import urlparse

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


LOOPBACK_HOSTS = {"localhost", "127.0.0.1", "::1"}
DEFAULT_OFF_CORPUS_PATH = Path.home() / ".forge" / "local-memory.json"


def validate_url(url: str) -> None:
    """Refuse to send the bearer key over cleartext to a non-local host."""
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ValueError(f"invalid --url {url!r}: expected an http(s) URL with a host")
    if parsed.scheme == "http" and parsed.hostname not in LOOPBACK_HOSTS:
        raise ValueError(
            f"refusing to send bearer API key over cleartext http to non-local host "
            f"{parsed.hostname!r}; use https or a loopback --url")


def check_key_file_permissions(path: str) -> None:
    """Receipt custody requires 0600: refuse group/other-accessible keys."""
    mode = Path(path).stat().st_mode
    if mode & 0o077:
        raise PermissionError(
            f"key file {path} is group/other accessible (mode {mode & 0o777:04o}); "
            "chmod 600 it (0600 custody required)")


def load_off_corpus(path=None) -> list:
    """Load the real feature-off local memory store, if one exists.

    The OFF path consults this on-disk store (``--off-corpus-file`` or
    $FORGE_LOCAL_MEMORY_FILE or ~/.forge/local-memory.json), never the
    Nexus. Absence of the store is observed on the filesystem and
    yields an empty corpus (today's behaviour); seeded memory planted
    in the store surfaces in OFF hits and fails the verdict.
    """
    corpus_path = (Path(path) if path else
                   Path(os.environ.get("FORGE_LOCAL_MEMORY_FILE",
                                       DEFAULT_OFF_CORPUS_PATH)))
    if not corpus_path.is_file():
        # Absence is an empty corpus; an existing non-file (e.g. a
        # directory) is a misconfigured store and must FAIL, never be
        # indistinguishable from absent (which would let OFF pass on
        # an unexamined path).
        if corpus_path.exists() or corpus_path.is_symlink():
            raise RuntimeError(
                f"off corpus {corpus_path} exists but is not a file")
        return []
    try:
        text = corpus_path.read_text()
    except UnicodeDecodeError as e:
        raise RuntimeError(f"off corpus {corpus_path} is not valid UTF-8: {e}") from e
    data = json.loads(text)
    if not isinstance(data, list):
        raise RuntimeError(f"off corpus {corpus_path} must contain a JSON list")
    return data


def kip(url: str, key: str, command: str) -> dict:
    validate_url(url)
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
            OSError, json.JSONDecodeError, UnicodeDecodeError) as e:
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
        # Sanity count only: it counts unrelated local entries too, so
        # it must never count as recall surfacing (returning the count
        # would force FAIL for any non-empty off corpus even when the
        # seeded proposition did not leak).
        return []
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
    ap.add_argument("--off-corpus-file", default=None,
                    help="feature-off local memory store (JSON list); "
                         "default $FORGE_LOCAL_MEMORY_FILE or ~/.forge/local-memory.json")
    args = ap.parse_args()

    try:
        validate_url(args.url)
    except ValueError as e:
        print(f"FAIL: {e}")
        print("VERDICT: FAIL")
        return 1

    print("=== RECALL OFF (feature flag off — no Nexus consulted) ===")
    # Measured, not hardcoded: actually execute every ON query against
    # the feature-off path (no Nexus; the on-disk local store loaded by
    # load_off_corpus) via run_off_query and collect whatever surfaces.
    # A query that fails to execute counts as not run, so the verdict
    # cannot PASS on an unexecuted or leaking off path.
    try:
        off_corpus = load_off_corpus(args.off_corpus_file)
    except (OSError, json.JSONDecodeError, RuntimeError) as e:
        print(f"FAIL: cannot load local off-corpus store: {e}")
        print("VERDICT: FAIL")
        return 1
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
    print(f"surfaced: {off_hits} (queries run against off-corpus "
          f"{args.off_corpus_file or os.environ.get('FORGE_LOCAL_MEMORY_FILE', DEFAULT_OFF_CORPUS_PATH)}: "
          f"{len(off_corpus)} entries, {off_queries_run} queries run)")
    print()
    print("=== RECALL ON (pilot Nexus, HTTP /kip) ===")
    if not args.key_file:
        print("FAIL: --key-file required for ON mode")
        return 1
    try:
        check_key_file_permissions(args.key_file)
    except (OSError, PermissionError) as e:
        print(f"FAIL: {e}")
        print("VERDICT: FAIL")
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
