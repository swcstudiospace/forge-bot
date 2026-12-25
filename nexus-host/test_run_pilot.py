#!/usr/bin/env python3
# Origin: wanda
"""run-pilot.sh wipe guards: what it may delete and when it must refuse.

Run: python3 -m unittest test_run_pilot -v   (from nexus-host/)
"""
import fcntl
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "run-pilot.sh"
MARKER = ".forge-nexus-pilot-db"
LOCK = ".anda-nexus-writer.lock"


@unittest.skipUnless(shutil.which("flock") and shutil.which("realpath"), "needs flock and realpath")
class WipeGuardTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.db = self.home / "pilot" / "db"
        self.db.mkdir(parents=True)
        self.data = self.db / "data"
        self.data.write_text("keep")
        # A host that records that bootstrap was reached, then stops the run.
        self.reached = self.home / "bootstrapped"
        self.host = self.home / "host"
        self.host.write_text(f"#!/bin/sh\ntouch '{self.reached}'\nexit 7\n")
        self.host.chmod(0o755)

    def run_pilot(self, **extra):
        env = {"PATH": os.environ["PATH"], "HOME": str(self.home),
               "FORGE_NEXUS_HOST": str(self.host), "FORGE_NEXUS_DB": str(self.db), **extra}
        return subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=30)

    def fake_host(self, cosmo="C-2", cosmo_name="Cosmo (Super Intelligence)",
                  classes_order=None, classes_prefix="", classes_suffix="",
                  cosmo_prefix=""):
        """A host whose replies have the shape of the real one's: a status line, the
        reply's "handles" map, and the created concepts as id+name objects.
        classes_order overrides the handle pairs emitted in that order; the *_prefix /
        classes_suffix text is emitted outside the handles map."""
        def actor(handle, cid, name, prefix=""):
            payload = {"handles": {handle: cid},
                       "created": [{"id": cid, "name": name}]}
            return prefix + "status: Succeeded\n" + json.dumps(payload, indent=2) + "\n"

        class_pairs = classes_order or [("c1", "C-4"), ("c2", "C-5"), ("c3", "C-6"),
                                         ("c4", "C-7"), ("c5", "C-8")]
        classes_payload = {
            "handles": dict(class_pairs),
            "created": [{"id": f"C-{n}", "name": f"class {n - 3}"} for n in range(4, 9)],
        }
        outputs = {
            "actor-forge.kip": actor("forge", "C-1", "Forge (Duet review leg)"),
            "actor-cosmo.kip": actor("cosmo", cosmo, cosmo_name, prefix=cosmo_prefix),
            "actor-ove.kip": actor("ove", "C-3", "Ove (owner)"),
            "classes.kip": (classes_prefix + "status: Succeeded\n"
                            + json.dumps(classes_payload, indent=2) + "\n" + classes_suffix),
        }
        self.host.write_text(
            "#!/usr/bin/env python3\n"
            "import json, sys\n"
            f"OUTPUTS = {outputs!r}\n"
            "args = ' '.join(sys.argv)\n"
            "out = ''\n"
            "for needle, text in OUTPUTS.items():\n"
            "    if needle in args:\n"
            "        out = text\n"
            "        break\n"
            "if not out:\n"
            "    out = 'status: Succeeded\\n' + json.dumps({'handles': {}, 'created': []}) + '\\n'\n"
            "sys.stdout.write(out)\n"
        )

    def test_a_run_goes_through_when_the_concepts_get_the_ids_the_seeds_name(self):
        self.fake_host()
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("PILOT RUN DONE", done.stdout)

    def test_a_concept_under_another_id_stops_the_run(self):
        self.fake_host(cosmo="C-20")
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn("PILOT RUN DONE", done.stdout)

    def test_an_echoed_handle_pair_before_the_handles_map_does_not_count(self):
        # The spurious '"cosmo": "C-2"' precedes a handles map that really says C-20.
        self.fake_host(cosmo="C-20", cosmo_prefix='evidence: {"cosmo": "C-2"}\n')
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn("PILOT RUN DONE", done.stdout)

    def test_a_wrong_concept_name_under_the_right_handle_stops_the_run(self):
        self.fake_host(cosmo_name="Cosmo (Wrong leg)")
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn("PILOT RUN DONE", done.stdout)

    def test_an_id_that_only_matches_as_a_regex_stops_the_run(self):
        self.fake_host(cosmo="C.2")
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn("PILOT RUN DONE", done.stdout)

    def test_out_of_order_class_handles_stop_the_run(self):
        self.fake_host(classes_order=[("c2", "C-5"), ("c1", "C-4"), ("c3", "C-6"),
                                      ("c4", "C-7"), ("c5", "C-8")])
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn("PILOT RUN DONE", done.stdout)

    def test_a_conflicting_duplicate_class_pair_later_stops_the_run(self):
        self.fake_host(classes_suffix='later: {"c1": "C-99"}\n')
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn("PILOT RUN DONE", done.stdout)

    def test_an_earlier_class_token_preceding_the_pairs_stops_the_run(self):
        self.fake_host(classes_prefix='evidence: {"ref": "C-1"}\n')
        (self.db / MARKER).touch()
        done = self.run_pilot()
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn("PILOT RUN DONE", done.stdout)

    def test_log_override_never_truncates_a_file_that_is_not_a_pilot_log(self):
        (self.db / MARKER).touch()
        victim = self.home / "notes" / "api-key.txt"
        victim.parent.mkdir()
        victim.write_text("secret\n")
        self.assertNotEqual(self.run_pilot(FORGE_NEXUS_LOG=str(victim)).returncode, 0)
        self.assertEqual(victim.read_text(), "secret\n")
        self.assertFalse(self.reached.exists())

    def test_an_earlier_pilot_log_is_overwritten(self):
        (self.db / MARKER).touch()
        log = self.home / "stage" / "pilot.log"
        log.parent.mkdir()
        log.write_text("=== wipe + bootstrap ===\nold run\n")
        self.run_pilot(FORGE_NEXUS_LOG=str(log))
        self.assertTrue(self.reached.exists())
        self.assertNotIn("old run", log.read_text())

    def test_unmarked_non_empty_directory_is_not_wiped(self):
        self.assertNotEqual(self.run_pilot().returncode, 0)
        self.assertEqual(self.data.read_text(), "keep")
        self.assertFalse(self.reached.exists())

    def test_a_directory_is_no_host_binary(self):
        (self.db / MARKER).touch()
        self.assertNotEqual(self.run_pilot(FORGE_NEXUS_HOST=str(self.home)).returncode, 0)
        self.assertEqual(self.data.read_text(), "keep")

    def test_running_server_blocks_the_wipe(self):
        (self.db / MARKER).touch()
        with open(self.db / LOCK, "a") as server:
            fcntl.flock(server, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertNotEqual(self.run_pilot().returncode, 0)
        self.assertEqual(self.data.read_text(), "keep")
        self.assertFalse(self.reached.exists())

    def test_leftover_lock_file_does_not_block_a_marked_db(self):
        (self.db / MARKER).touch()
        (self.db / LOCK).write_text("12345\n")
        self.run_pilot()
        self.assertTrue(self.reached.exists())
        self.assertFalse(self.data.exists())
        self.assertTrue((self.db / MARKER).exists())


if __name__ == "__main__":
    unittest.main()
