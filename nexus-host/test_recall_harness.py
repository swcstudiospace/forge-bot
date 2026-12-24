#!/usr/bin/env python3
"""Focused regression checks for recall_harness (F-10, F-15).

Run: python3 -m unittest test_recall_harness -v   (from nexus-host/)
"""
import unittest
import urllib.error
import urllib.request
from unittest import mock

import recall_harness as rh

SEEDED = [{"id": "P-1",
           "text": "canonical_order (Cosmo trading data layer) must_satisfy total order"}]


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


class FirstResultTests(unittest.TestCase):
    def test_empty_results_is_an_error_not_indexerror(self):
        with self.assertRaises(RuntimeError):
            rh.first_result({"status": "succeeded", "results": []})

    def test_missing_or_malformed_results_is_an_error(self):
        for bad in [{}, {"results": None}, {"results": "x"}, [], None, "x"]:
            with self.assertRaises(RuntimeError, msg=repr(bad)):
                rh.first_result(bad)

    def test_well_formed_result_is_returned(self):
        self.assertEqual(
            rh.first_result({"results": [{"result": ["P-1"]}]}), ["P-1"])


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
        import io, os, tempfile
        from contextlib import redirect_stdout
        with tempfile.NamedTemporaryFile("w", delete=False) as fh:
            fh.write("k"); path = fh.name
        try:
            argv = ["recall_harness.py", "--key-file", path]
            for bad in ([], "x", 42, None):
                with mock.patch.object(rh, "kip", return_value=bad), \
                     mock.patch("sys.argv", argv), \
                     redirect_stdout(io.StringIO()):
                    self.assertEqual(rh.main(), 1, repr(bad))
        finally:
            os.unlink(path)


class KipErrorTests(unittest.TestCase):
    def test_http_and_url_errors_become_runtime_error(self):
        for exc in (urllib.error.URLError("refused"),
                    urllib.error.HTTPError("http://x", 500, "err", {}, None)):
            with mock.patch.object(urllib.request, "urlopen", side_effect=exc):
                with self.assertRaises(RuntimeError):
                    rh.kip("http://127.0.0.1:8094", "k", "FIND(?p.id) WHERE {}")


if __name__ == "__main__":
    unittest.main()
