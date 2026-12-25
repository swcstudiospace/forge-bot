#!/usr/bin/env python3
# Origin: wanda
"""run-pilot.sh wipe guards: what it may delete and when it must refuse.

Run: python3 -m unittest test_run_pilot -v   (from nexus-host/)
"""

import fcntl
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
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.home),
            "FORGE_NEXUS_HOST": str(self.host),
            "FORGE_NEXUS_DB": str(self.db),
            **extra,
        }
        return subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=30)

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
