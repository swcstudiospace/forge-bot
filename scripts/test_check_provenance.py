# Origin: forge
"""Tests for check_provenance.py. Run with `python3 -I scripts/test_check_provenance.py`."""

from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("gate", Path(__file__).with_name("check_provenance.py"))
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)

COMMIT = "a" * 40
SOURCES = f"""
[lib]
url = "https://example.invalid/lib"
commit = "{COMMIT}"
licence = "MIT"
use = "code"
excluded = ["vendor/shell"]

[notes]
url = "https://example.invalid/notes"
commit = "{COMMIT}"
licence = "NONE"
use = "ideas"
"""
NOTICE = "lib, https://example.invalid/lib"


class Gate(unittest.TestCase):
    def errors(self, files: dict[str, str], sources: str = SOURCES, notice: str = NOTICE) -> list[str]:
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name, text in ({"sources.toml": sources, "NOTICE": notice} | files).items():
                (root / name).write_text(text, encoding="utf-8")
            return gate.check(root, list(files))

    def refused(self, text: str, because: str, **kwargs: str) -> None:
        found = self.errors({"a.py": text}, **kwargs)
        self.assertEqual(len(found), 1, found)
        self.assertIn(because, found[0])

    def test_files_with_a_recorded_origin_pass(self) -> None:
        files = {
            "a.py": "# Origin: forge\n",
            "b.rt": "// Origin: lib:src/b.rt\n",
            "c.sh": "#!/bin/sh\n# Origin: forge\n",
            "d.antt": "-- Origin: forge\n",
            "e.erl": "%% Origin: forge\n",
        }
        self.assertEqual(self.errors(files), [])

    def test_only_code_needs_an_origin(self) -> None:
        self.assertEqual(self.errors({"a.md": "text\n", "a.jsonl": "{}\n"}), [])

    def test_a_file_without_an_origin_is_refused(self) -> None:
        self.refused("print(1)\n", "no 'Origin:' comment")
        self.refused("\n\n\n\n\n# Origin: forge\n", "no 'Origin:' comment")
        self.refused('text = "Origin: forge"\n', "no 'Origin:' comment")

    def test_a_port_needs_a_known_source_and_a_path(self) -> None:
        self.refused("# Origin: other:a.py\n", "unknown source")
        self.refused("# Origin: lib\n", "give the path")
        self.refused("# Origin: lib:../a.py\n", "give the path")
        self.refused("# Origin: lib:/a.py\n", "give the path")

    def test_an_ideas_only_source_cannot_be_ported(self) -> None:
        self.refused("# Origin: notes:a.py\n", "ideas only")

    def test_an_excluded_path_cannot_be_ported(self) -> None:
        self.refused("# Origin: lib:vendor/shell/a.py\n", "excluded")

    def test_a_port_needs_its_notice(self) -> None:
        self.refused("# Origin: lib:a.py\n", "not named in NOTICE", notice="")

    def test_the_manifest_must_pin_and_license_every_source(self) -> None:
        for broken, because in (
            (SOURCES.replace(COMMIT, "main", 1), "40-digit"),
            (SOURCES.replace('licence = "MIT"', 'licence = ""'), "no licence"),
            (SOURCES.replace('use = "ideas"', 'use = "code"'), "must be 'ideas'"),
            (SOURCES.replace("https://", "http://", 1), "not https"),
        ):
            with self.subTest(because):
                found = self.errors({}, sources=broken)
                self.assertTrue(any(because in error for error in found), found)

    def test_a_listed_file_that_is_missing_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "sources.toml").write_text(SOURCES, encoding="utf-8")
            self.assertEqual(len(gate.check(Path(folder), ["gone.py"])), 1)


if __name__ == "__main__":
    unittest.main()
