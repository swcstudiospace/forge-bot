#!/usr/bin/env python3
# Origin: wanda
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
import http.client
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
    "FIND(COUNT(?a)) WHERE { ?a ASSERTION {} }",
]

# PASS requires the structural query (index 1) to succeed and surface the
# seeded canonical_order -> must_satisfy proposition; unrelated hits from
# other queries (or a failed structural query) must not produce a PASS.
STRUCTURAL_QUERY_INDEX = 1
SEEDED_PROPOSITION_ID = "P-1"


def structural_hit(status: object, result: object) -> bool:
    """True iff the structural query succeeded and surfaced P-1 exactly."""
    return status == "succeeded" and isinstance(result, list) and SEEDED_PROPOSITION_ID in result


LOOPBACK_HOSTS = {"localhost", "127.0.0.1", "::1"}
DEFAULT_OFF_CORPUS_PATH = Path.home() / ".forge" / "local-memory.json"


def validate_url(url: str) -> None:
    """Refuse to send the bearer key anywhere but loopback.

    The pilot server is documented at 127.0.0.1:8094, so an https URL
    to any other host is a typo (or a redirect target) that would leak
    the key; loopback-only for both schemes, no URL credentials.
    """
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ValueError(f"invalid --url {url!r}: expected an http(s) URL with a host")
    if parsed.username or parsed.password:
        raise ValueError(f"invalid --url {url!r}: credentials in URL are refused")
    if parsed.hostname not in LOOPBACK_HOSTS:
        raise ValueError(
            f"refusing to send bearer API key to non-loopback host "
            f"{parsed.hostname!r}; the pilot server is loopback (http://127.0.0.1:8094)"
        )


def check_key_file_permissions(path: str) -> None:
    """Receipt custody requires 0600: refuse group/other-accessible keys."""
    mode = Path(path).stat().st_mode
    if mode & 0o077:
        raise PermissionError(
            f"key file {path} is group/other accessible (mode {mode & 0o777:04o}); chmod 600 it (0600 custody required)"
        )


def load_off_corpus(path=None) -> list:
    """Load the real feature-off local memory store, if one exists.

    The OFF path consults this on-disk store (``--off-corpus-file`` or
    $FORGE_LOCAL_MEMORY_FILE or ~/.forge/local-memory.json), never the
    Nexus. Absence of the store is observed on the filesystem and
    yields an empty corpus (today's behaviour); seeded memory planted
    in the store surfaces in OFF hits and fails the verdict.
    """
    # An explicitly supplied path (--off-corpus-file or
    # $FORGE_LOCAL_MEMORY_FILE) that is absent is a mis-pointed store,
    # never an honestly-empty one: fail instead of PASSing OFF on zero
    # queries against real data. Only the unconfigured default may be
    # absent-as-empty (fresh machine, no local memory store yet).
    if path is not None:
        # An explicitly supplied empty path is still explicit
        # (mis-pointed store), never the unconfigured default.
        if path == "":
            raise RuntimeError(
                "off corpus path was explicitly supplied as empty "
                "(--off-corpus-file/$FORGE_LOCAL_MEMORY_FILE); "
                "refusing to treat it as the default store"
            )
        corpus_path, explicit = Path(path), True
    elif "FORGE_LOCAL_MEMORY_FILE" in os.environ:
        corpus_path = Path(os.environ["FORGE_LOCAL_MEMORY_FILE"])
        explicit = True
    else:
        corpus_path, explicit = DEFAULT_OFF_CORPUS_PATH, False
    if not corpus_path.is_file():
        if corpus_path.exists() or corpus_path.is_symlink():
            raise RuntimeError(f"off corpus {corpus_path} exists but is not a file")
        if explicit:
            raise RuntimeError(
                f"off corpus {corpus_path} was explicitly supplied "
                f"(--off-corpus-file/$FORGE_LOCAL_MEMORY_FILE) but does not exist; "
                f"refusing to treat a missing store as empty"
            )
        return []
    try:
        text = corpus_path.read_text()
    except UnicodeDecodeError as e:
        raise RuntimeError(f"off corpus {corpus_path} is not valid UTF-8: {e}") from e
    data = json.loads(text)
    if not isinstance(data, list):
        raise RuntimeError(f"off corpus {corpus_path} must contain a JSON list")
    return validate_off_corpus(data, corpus_path)


# Explicit off-corpus schema: each entry is an object with a non-empty
# string `id` and string-valued text/structured fields when present.
OFF_TEXT_FIELDS = ("text", "subject", "predicate", "object", "name")


def validate_off_corpus(data: list, path=None) -> list:
    for i, p in enumerate(data):
        where = f"off corpus {path} entry {i}" if path else f"off corpus entry {i}"
        if not isinstance(p, dict):
            raise RuntimeError(f"{where} must be an object, got {type(p).__name__}")
        if not isinstance(p.get("id"), str) or not p.get("id"):
            raise RuntimeError(f"{where} must have a non-empty string id")
        for f in OFF_TEXT_FIELDS:
            if f in p and not isinstance(p[f], str):
                raise RuntimeError(f"{where} field {f!r} must be a string")
    return data


def _off_entry_id(p) -> str:
    if not isinstance(p, dict) or not isinstance(p.get("id"), str) or not p.get("id"):
        raise RuntimeError(f"malformed off-corpus entry (missing string id): {p!r}")
    return p["id"]


def _off_haystacks(p) -> list:
    # Deep-collect every string (keys and values, nested objects/lists)
    # so a leaked proposition stored under a different schema
    # ({subject_id, predicate_id, ...} or {proposition:{...}}) still
    # surfaces instead of silently PASSing OFF on unknown fields.
    out = []

    def walk(v):
        if isinstance(v, str):
            out.append(v)
        elif isinstance(v, dict):
            for k, val in v.items():
                walk(k)
                walk(val)
        elif isinstance(v, (list, tuple)):
            for val in v:
                walk(val)

    walk(p)
    return out


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Never follow redirects: a 3xx must not re-POST (with the
    Authorization header) to a different host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def kip(url: str, key: str, command: str) -> dict:
    validate_url(url)
    # A corrupt key (embedded CR/LF or non-ASCII) would make header
    # construction raise ValueError: fail as a RuntimeError verdict.
    if any(ord(c) < 32 or ord(c) > 126 for c in key):
        raise RuntimeError("/kip request failed: bearer key contains CR/LF or non-ASCII characters")
    body = json.dumps(
        {
            "method": "execute_kip",
            "params": {"kip": "2.0", "operations": [{"command": command}]},
        }
    ).encode()
    try:
        req = urllib.request.Request(
            url.rstrip("/") + "/kip",
            data=body,
            method="POST",
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
        )
        opener = urllib.request.build_opener(_NoRedirectHandler())
        with opener.open(req, timeout=15) as resp:
            return json.loads(resp.read())
    except (
        urllib.error.HTTPError,
        urllib.error.URLError,
        TimeoutError,
        OSError,
        ValueError,
        json.JSONDecodeError,
        UnicodeDecodeError,
        http.client.HTTPException,
    ) as e:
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
        # Match free text and structured fields (subject/predicate/
        # object/name): a leaked structured proposition must surface.
        return [_off_entry_id(p) for p in corpus if any(term in h for h in _off_haystacks(p))]
    if "COUNT" in query and "ASSERTION" in query:
        # Sanity count only: it counts unrelated local entries too, so
        # it must never count as recall surfacing (returning the count
        # would force FAIL for any non-empty off corpus even when the
        # seeded proposition did not leak).
        return []
    m = re.search(r'name: "([^"]+)"', query)
    if m:
        name = m.group(1)
        pred_m = re.search(r'"([^"]+)"\s*,\s*\?', query)
        pred = pred_m.group(1) if pred_m else "must_satisfy"
        return [
            _off_entry_id(p)
            for p in corpus
            if any(name in h for h in _off_haystacks(p)) and any(pred in h or h == pred for h in _off_haystacks(p))
        ]
    return []


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8094")
    ap.add_argument("--key-file", default=None)
    ap.add_argument(
        "--off-corpus-file",
        default=None,
        help="feature-off local memory store (JSON list); "
        "default $FORGE_LOCAL_MEMORY_FILE or ~/.forge/local-memory.json",
    )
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
    print(
        f"surfaced: {off_hits} (queries run against off-corpus "
        f"{args.off_corpus_file or os.environ.get('FORGE_LOCAL_MEMORY_FILE', DEFAULT_OFF_CORPUS_PATH)}: "
        f"{len(off_corpus)} entries, {off_queries_run} queries run)"
    )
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
    except (OSError, UnicodeDecodeError) as e:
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
    passed = (
        structural_hit(structural_status, structural_result)
        and off_queries_run == len(QUERIES)
        and not off_hits
        and not off_errors
    )
    print(f"ON surfaced proposition id sets: {surfaced_ids}")
    print(f"OFF surfaced: {off_hits}")
    print("VERDICT:", "PASS — recall-on surfaces seeded memory; recall-off surfaces nothing" if passed else "FAIL")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
