#!/usr/bin/env python3
# Origin: wanda
"""Focused regression checks for recall_harness (F-10, F-15).

Run: python3 -m unittest test_recall_harness -v   (from nexus-host/)
"""

import http.client
import unittest
import urllib.error
import urllib.request
from unittest import mock

import recall_harness as rh

SEEDED = [{"id": "P-1", "text": "canonical_order (Cosmo trading data layer) must_satisfy total order"}]


class OffQueryTests(unittest.TestCase):
    def test_empty_off_corpus_surfaces_nothing_for_every_query(self):
        for q in rh.QUERIES:
            self.assertEqual(rh.run_off_query(q, []), [], q)

    def test_seeded_memory_leaking_into_off_path_would_surface(self):
        # F-10 falsifiability: stocking the off corpus with the seeded
        # proposition makes the ON queries surface it, so the OFF
        # verdict check (not off_hits) can actually fail.
        surfaced = [rh.run_off_query(q, SEEDED) for q in rh.QUERIES]
        self.assertIn(["P-1"], surfaced)
        self.assertTrue(any(surfaced))

    def test_count_sanity_query_never_counts_as_surfacing(self):
        # F-56: unrelated off entries must not make COUNT a hit.
        unrelated = [{"id": "P-9", "text": "unrelated local note"}]
        count_q = next(q for q in rh.QUERIES if "COUNT" in q)
        self.assertEqual(rh.run_off_query(count_q, unrelated), [])
        self.assertEqual(rh.run_off_query(count_q, SEEDED), [])


class FirstResultTests(unittest.TestCase):
    def test_empty_results_is_an_error_not_indexerror(self):
        with self.assertRaises(RuntimeError):
            rh.first_result({"status": "succeeded", "results": []})

    def test_missing_or_malformed_results_is_an_error(self):
        for bad in [{}, {"results": None}, {"results": "x"}, [], None, "x"]:
            with self.assertRaises(RuntimeError, msg=repr(bad)):
                rh.first_result(bad)

    def test_well_formed_result_is_returned(self):
        self.assertEqual(rh.first_result({"results": [{"result": ["P-1"]}]}), ["P-1"])


class StructuralHitTests(unittest.TestCase):
    def test_requires_succeeded_and_exact_seeded_id(self):
        self.assertTrue(rh.structural_hit("succeeded", ["P-1"]))
        self.assertFalse(rh.structural_hit("failed", ["P-1"]))
        self.assertFalse(rh.structural_hit("succeeded", ["P-9"]))
        self.assertFalse(rh.structural_hit("succeeded", []))
        self.assertFalse(rh.structural_hit("succeeded", "P-1"))
        self.assertFalse(rh.structural_hit(None, None))

    def test_main_non_object_response_is_fail_not_attribute_error(self):
        # F-22: main() must validate shape (first_result) before .get("status").
        import io
        import os
        import tempfile
        from contextlib import redirect_stdout

        with tempfile.NamedTemporaryFile("w", delete=False) as fh:
            fh.write("k")
            path = fh.name
        os.chmod(path, 0o600)
        try:
            argv = ["recall_harness.py", "--key-file", path]
            for bad in ([], "x", 42, None):
                # Mock the off store empty: a real developer store must
                # not mask the first_result regression with another FAIL.
                with (
                    mock.patch.object(rh, "kip", return_value=bad),
                    mock.patch.object(rh, "load_off_corpus", return_value=[]),
                    mock.patch("sys.argv", argv),
                    redirect_stdout(io.StringIO()) as out,
                ):
                    self.assertEqual(rh.main(), 1, repr(bad))
                self.assertIn("malformed /kip response", out.getvalue())
        finally:
            os.unlink(path)


class KipErrorTests(unittest.TestCase):
    def _opener(self, **kw):
        op = mock.MagicMock(**kw)
        return mock.patch.object(urllib.request, "build_opener", return_value=op), op

    def test_http_and_url_errors_become_runtime_error(self):
        for exc in (
            urllib.error.URLError("refused"),
            urllib.error.HTTPError("http://x", 500, "err", {}, None),
            urllib.error.HTTPError("http://127.0.0.1:8094/kip", 302, "Redirect", {}, None),
        ):
            patcher, op = self._opener()
            op.open.side_effect = exc
            with patcher, self.assertRaises(RuntimeError):
                rh.kip("http://127.0.0.1:8094", "k", "FIND(?p.id) WHERE {}")

    def test_trailing_slash_url_and_bad_key_are_runtime_errors(self):
        # F-85: trailing slash normalises (no //kip); a CR/LF key is a
        # RuntimeError verdict, not a header-construction traceback.
        resp = mock.MagicMock()
        resp.read.return_value = b'{"results":[{"result":[]}]}'
        resp.__enter__.return_value = resp
        resp.__exit__.return_value = False
        patcher, op = self._opener()
        op.open.return_value = resp
        with patcher:
            rh.kip("http://127.0.0.1:8094/", "k", "FIND(?p.id) WHERE {}")
            called_url = op.open.call_args.args[0].full_url
            self.assertEqual(called_url, "http://127.0.0.1:8094/kip")
            with self.assertRaises(RuntimeError):
                rh.kip("http://127.0.0.1:8094", "bad\r\nkey", "FIND(?p.id) WHERE {}")

    def test_malformed_http_becomes_runtime_error(self):
        # F-118: http.client.HTTPException (BadStatusLine from
        # opener.open, IncompleteRead from resp.read) is neither
        # URLError/OSError/ValueError; kip() must wrap it as
        # RuntimeError so main() reports FAIL, not a traceback.
        patcher, op = self._opener()
        op.open.side_effect = http.client.BadStatusLine("garbage")
        with patcher, self.assertRaises(RuntimeError):
            rh.kip("http://127.0.0.1:8094", "k", "FIND(?p.id) WHERE {}")
        resp = mock.MagicMock()
        resp.read.side_effect = http.client.IncompleteRead(b"partial")
        resp.__enter__.return_value = resp
        resp.__exit__.return_value = False
        patcher, op = self._opener()
        op.open.return_value = resp
        with patcher, self.assertRaises(RuntimeError):
            rh.kip("http://127.0.0.1:8094", "k", "FIND(?p.id) WHERE {}")

    def test_redirect_handler_never_follows(self):
        h = rh._NoRedirectHandler()
        self.assertIsNone(h.redirect_request(None, None, 307, "", {}, "https://evil.example/"))

    def test_non_utf8_response_body_becomes_runtime_error(self):
        # F-84: json.loads on a non-UTF-8 body raises UnicodeDecodeError
        # (a ValueError sibling of JSONDecodeError); kip() must wrap it
        # as RuntimeError so main() reports FAIL, not a traceback.
        resp = mock.MagicMock()
        resp.read.return_value = b"\xff\xff\xff"
        resp.__enter__.return_value = resp
        resp.__exit__.return_value = False
        patcher, op = self._opener()
        op.open.return_value = resp
        with patcher, self.assertRaises(RuntimeError):
            rh.kip("http://127.0.0.1:8094", "k", "FIND(?p.id) WHERE {}")


class UrlAndKeyGuardTests(unittest.TestCase):
    def test_validate_url_refuses_cleartext_nonlocal_and_bad_schemes(self):
        for bad in [
            "http://nexus.example:8094",
            "http://forge.example:8094",
            "https://forge.example:8094",
            "https://nexus.example:8094",
            "http://user:pass@127.0.0.1:8094",
            "ftp://127.0.0.1:8094",
            "127.0.0.1:8094",
        ]:
            with self.assertRaises(ValueError, msg=bad):
                rh.validate_url(bad)
        for ok in ["http://127.0.0.1:8094", "http://localhost:8094", "https://127.0.0.1:8094", "https://[::1]:8094"]:
            rh.validate_url(ok)
        with self.assertRaises(ValueError):
            rh.kip("http://nexus.example:8094", "k", "FIND(?p.id) WHERE {}")

    def test_non_utf8_key_file_is_fail_not_traceback(self):
        # F-92: a non-UTF-8 key file raises UnicodeDecodeError (not
        # OSError) on text-mode read; main() must report FAIL.
        import io
        import os
        import tempfile
        from contextlib import redirect_stdout

        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "key")
            with open(p, "wb") as fh:
                fh.write(b"\xff\xfe\xff")
            os.chmod(p, 0o600)
            out = io.StringIO()
            with (
                mock.patch.object(rh, "load_off_corpus", return_value=[]),
                mock.patch("sys.argv", ["recall_harness.py", "--key-file", p]),
                redirect_stdout(out),
            ):
                self.assertEqual(rh.main(), 1)
            self.assertIn("FAIL: cannot read --key-file", out.getvalue())

    def test_key_file_permissions_require_owner_only(self):
        import os
        import tempfile

        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "key")
            with open(p, "w") as fh:
                fh.write("k")
            os.chmod(p, 0o644)
            with self.assertRaises(PermissionError):
                rh.check_key_file_permissions(p)
            os.chmod(p, 0o600)
            rh.check_key_file_permissions(p)


class OffCorpusLoadTests(unittest.TestCase):
    def test_missing_store_is_empty_present_store_loads(self):
        import json
        import os
        import tempfile

        with tempfile.TemporaryDirectory() as d:
            # Explicitly supplied but absent: mis-pointed store, FAIL.
            with self.assertRaises(RuntimeError):
                rh.load_off_corpus(os.path.join(d, "absent.json"))
            # Unconfigured default absent (no env override): empty.
            # Point the import-captured default at the temp dir too,
            # or a real ~/.forge/local-memory.json on this machine
            # would make the empty-default assertion fail ambiently.
            with (
                mock.patch.dict(os.environ, {}, clear=True),
                mock.patch.object(rh, "DEFAULT_OFF_CORPUS_PATH", rh.Path(d) / "no-default.json"),
            ):
                self.assertEqual(rh.load_off_corpus(), [])
            present = os.path.join(d, "corpus.json")
            with open(present, "w") as fh:
                json.dump(SEEDED, fh)
            self.assertEqual(rh.load_off_corpus(present), SEEDED)

    def test_empty_explicit_store_path_fails(self):
        # F-78: an empty explicit --off-corpus-file is still explicit,
        # never the unconfigured-default fallback.
        import os

        with self.assertRaises(RuntimeError):
            rh.load_off_corpus("")
        with mock.patch.dict(os.environ, {"FORGE_LOCAL_MEMORY_FILE": ""}), self.assertRaises(RuntimeError):
            rh.load_off_corpus()

    def test_explicit_env_missing_store_fails(self):
        import os
        import tempfile

        with (
            tempfile.TemporaryDirectory() as d,
            mock.patch.dict(os.environ, {"FORGE_LOCAL_MEMORY_FILE": os.path.join(d, "gone.json")}),
            self.assertRaises(RuntimeError),
        ):
            rh.load_off_corpus()

    def test_malformed_entry_fails_cleanly_not_keyerror(self):
        import json
        import os
        import tempfile

        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "corpus.json")
            with open(p, "w") as fh:
                json.dump([{"text": "canonical_order must_satisfy x"}], fh)
            with self.assertRaises(RuntimeError):
                rh.load_off_corpus(p)
        with self.assertRaises(RuntimeError):
            rh.run_off_query(rh.QUERIES[0], [{"text": "canonical_order"}])

    def test_nested_id_schema_entry_surfaces_in_off_queries(self):
        # F-84: a leaked proposition under a nested/id schema must
        # surface via deep haystacks, not PASS on unknown fields.
        entry = [{"id": "local-1", "proposition": {"subject_id": "canonical_order", "predicate_id": "must_satisfy"}}]
        surfaced = [rh.run_off_query(q, entry) for q in rh.QUERIES]
        self.assertTrue(any(surfaced), surfaced)

    def test_structured_entry_surfaces_in_off_queries(self):
        entry = [
            {
                "id": "P-1",
                "subject": "canonical_order (Cosmo trading data layer)",
                "predicate": "must_satisfy",
                "object": "total order",
            }
        ]
        surfaced = [rh.run_off_query(q, entry) for q in rh.QUERIES]
        self.assertIn(["P-1"], surfaced)
        self.assertTrue(any(surfaced))

    def _main_with_off_corpus(self, entries):
        import io
        import json
        import os
        import tempfile
        from contextlib import redirect_stdout

        with tempfile.TemporaryDirectory() as d:
            key_path = os.path.join(d, "key")
            with open(key_path, "w") as fh:
                fh.write("k")
            os.chmod(key_path, 0o600)
            off_path = os.path.join(d, "off.json")
            with open(off_path, "w") as fh:
                json.dump(entries, fh)
            argv = ["recall_harness.py", "--key-file", key_path, "--off-corpus-file", off_path]
            ok = {"status": "succeeded", "results": [{"result": ["P-1"]}]}
            with (
                mock.patch.object(rh, "kip", return_value=ok),
                mock.patch("sys.argv", argv),
                redirect_stdout(io.StringIO()),
            ):
                return rh.main()

    def test_existing_directory_off_store_is_error_not_empty(self):
        # F-57: an existing non-file store must fail, not look absent.
        import tempfile

        with tempfile.TemporaryDirectory() as d, self.assertRaises(RuntimeError):
            rh.load_off_corpus(d)

    def test_unrelated_off_entries_do_not_fail_verdict(self):
        # F-56 integration: unrelated entries surface nothing.
        unrelated = [{"id": "P-9", "text": "unrelated local note"}]
        self.assertEqual(self._main_with_off_corpus(unrelated), 0)

    def test_seeded_off_store_fails_verdict__empty_store_passes(self):
        # F-35: main() consults the on-disk off store; memory planted
        # there surfaces in OFF and must fail the verdict.
        self.assertEqual(self._main_with_off_corpus(SEEDED), 1)
        self.assertEqual(self._main_with_off_corpus([]), 0)


if __name__ == "__main__":
    unittest.main()
