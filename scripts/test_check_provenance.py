# Origin: wanda
"""Tests for check_provenance.py. Run with `python3 -I scripts/test_check_provenance.py`."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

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
            "a.py": "# Origin: wanda\n",
            "b.rt": "// Origin: lib:src/b.rt\n",
            "c.sh": "#!/bin/sh\n# Origin: wanda\n",
            "d.antt": "-- Origin: wanda\n",
            "e.erl": "%% Origin: wanda\n",
            "f.mjs": "// Origin: wanda\n",
            "g.cjs": "#!/usr/bin/env node\n// Origin: wanda\n",
        }
        self.assertEqual(self.errors(files), [])

    def test_only_code_needs_an_origin(self) -> None:
        names = "a.md a.jsonl a.json a.toml a.lock a.PNG go.mod .gitignore .bazelversion LICENSE CODEOWNERS"
        self.assertEqual(self.errors(dict.fromkeys(names.split(), "text\n")), [])

    def test_a_file_of_an_unlisted_kind_is_code(self) -> None:
        for name in ("a.yml", "a.mjs", "a.java", "a.css", "Dockerfile", "Makefile", ".bazelrc", "tool"):
            with self.subTest(name):
                found = self.errors({name: "text\n"})
                self.assertEqual(len(found), 1, found)
                self.assertIn("no 'Origin:' comment", found[0])

    def test_a_shebang_makes_a_data_file_code(self) -> None:
        self.assertEqual(len(self.errors({"a.json": "#!/bin/sh\n"})), 1)

    def test_a_file_without_an_origin_is_refused(self) -> None:
        self.refused("print(1)\n", "no 'Origin:' comment")
        self.refused("\n\n\n\n\n# Origin: wanda\n", "no 'Origin:' comment")
        self.refused('text = "Origin: wanda"\n', "no 'Origin:' comment")
        for name in ("a.mjs", "a.cjs"):
            self.assertIn("no 'Origin:' comment", self.errors({name: "export {};\n"})[0])

    def test_a_port_needs_a_known_source_and_a_path(self) -> None:
        self.refused("# Origin: other:a.py\n", "unknown source")
        self.refused("# Origin: lib\n", "give the path")
        self.refused("# Origin: lib:../a.py\n", "give the path")
        self.refused("# Origin: lib:/a.py\n", "give the path")
        self.refused("# Origin: lib://vendor/shell/a.py\n", "give the path")

    def test_an_ideas_only_source_cannot_be_ported(self) -> None:
        self.refused("# Origin: notes:a.py\n", "ideas only")

    def test_an_excluded_path_cannot_be_ported(self) -> None:
        self.refused("# Origin: lib:vendor/shell/a.py\n", "excluded")

    def test_a_port_needs_its_notice(self) -> None:
        self.refused("# Origin: lib:a.py\n", "not named in NOTICE", notice="")

    def test_the_notice_must_name_the_whole_url(self) -> None:
        port = {"a.py": "# Origin: lib:a.py\n"}
        for notice in ("https://example.invalid/lib-fork", "https://example.invalid/lib/other"):
            with self.subTest(notice):
                self.refused(port["a.py"], "not named in NOTICE", notice=notice)
        for notice in ("See <https://example.invalid/lib>.", "(https://example.invalid/lib/), MIT"):
            with self.subTest(notice):
                self.assertEqual(self.errors(port, notice=notice), [])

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

    def test_code_is_found_by_suffix_in_any_case_name_or_shebang(self) -> None:
        for name, text in (("a.PY", "x\n"), ("b.Ex", "x\n"), ("BUILD", "x\n"), ("tool", "#!/bin/sh\n")):
            with self.subTest(name):
                self.assertEqual(len(self.errors({name: text})), 1)

    def test_excluded_must_be_a_list_of_paths(self) -> None:
        for value in ('"vendor/shell"', "1", '[""]', '["/vendor/shell"]', '["a/../vendor"]'):
            with self.subTest(value):
                broken = SOURCES.replace('["vendor/shell"]', value)
                found = self.errors({"a.py": "# Origin: lib:vendor/shell/a.py\n"}, sources=broken)
                self.assertTrue(any("not a list of paths" in error for error in found), found)
                self.assertTrue(any(error.startswith("a.py:") for error in found), found)

    def test_a_per_host_file_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "sources.toml").write_text(SOURCES, encoding="utf-8")
            found = gate.check(Path(folder), ["user.bazelrc", "local/rattle.sh"])
            self.assertEqual(len(found), 2, found)

    def test_a_source_must_already_be_cleared_in_the_base(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name, text in (("sources.toml", SOURCES), ("NOTICE", NOTICE), ("a.py", "# Origin: lib:a.py\n")):
                (root / name).write_text(text, encoding="utf-8")
            self.assertEqual(gate.check(root, ["a.py"], cleared=SOURCES), [])
            found = gate.check(root, ["a.py"], cleared="")
            self.assertEqual(len(found), 1, found)
            self.assertIn("unknown source", found[0])

    def test_the_base_entry_decides_what_may_be_ported(self) -> None:
        loosened = SOURCES.replace('["vendor/shell"]', "[]")
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name, text in (
                ("sources.toml", loosened),
                ("NOTICE", NOTICE),
                ("a.py", "# Origin: lib:vendor/shell/a.py\n"),
            ):
                (root / name).write_text(text, encoding="utf-8")
            found = gate.check(root, ["a.py"], cleared=SOURCES)
            self.assertEqual(len(found), 1, found)
            self.assertIn("excluded", found[0])

    def test_a_listed_file_that_is_missing_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "sources.toml").write_text(SOURCES, encoding="utf-8")
            self.assertEqual(len(gate.check(Path(folder), ["gone.py"])), 1)


class Main(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / "sources.toml").write_text(SOURCES, encoding="utf-8")
        (self.root / "NOTICE").write_text(NOTICE, encoding="utf-8")

    def run_main(self, arguments: list[str], names: list[str]) -> tuple[int, str]:
        output = io.StringIO()
        with (
            mock.patch.object(gate, "ROOT", self.root),
            mock.patch.object(gate, "listed", lambda root: names),
            contextlib.redirect_stdout(output),
        ):
            status = gate.main(arguments)
        return status, output.getvalue()

    def test_wrong_arguments_print_the_usage(self) -> None:
        for arguments in (["x"], ["--cleared"], ["--base", "f"], ["--cleared", "f", "g"]):
            with self.subTest(arguments):
                status, output = self.run_main(arguments, [])
                self.assertEqual(status, 2)
                self.assertIn("usage:", output)

    def test_the_exit_status_says_whether_the_check_passed(self) -> None:
        (self.root / "a.py").write_text("# Origin: wanda\n", encoding="utf-8")
        (self.root / "b.py").write_text("x\n", encoding="utf-8")
        self.assertEqual(self.run_main([], ["a.py"]), (0, "provenance check: ok\n"))
        status, output = self.run_main([], ["b.py"])
        self.assertEqual(status, 1)
        self.assertIn("b.py: no 'Origin:'", output)
        self.assertIn("provenance check: FAIL", output)

    def test_the_cleared_manifest_is_read_from_its_file(self) -> None:
        (self.root / "a.py").write_text("# Origin: lib:a.py\n", encoding="utf-8")
        cleared = self.root / "cleared.toml"
        cleared.write_text("", encoding="utf-8")
        status, output = self.run_main(["--cleared", str(cleared)], ["a.py"])
        self.assertEqual(status, 1)
        self.assertIn("unknown source", output)

    def test_an_unreadable_base_manifest_never_passes(self) -> None:
        cleared = self.root / "cleared.toml"
        cleared.write_text("[lib\n", encoding="utf-8")
        with self.assertRaises(tomllib.TOMLDecodeError):
            self.run_main(["--cleared", str(cleared)], [])


class Listed(unittest.TestCase):
    def test_lists_tracked_and_new_files_but_not_ignored_ones(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            # The developer's own git settings must not change what is listed.
            environment = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
            environment |= {"HOME": folder, "XDG_CONFIG_HOME": folder, "GIT_CONFIG_NOSYSTEM": "1"}
            root = Path(folder) / "repository"
            root.mkdir()
            with mock.patch.dict(os.environ, environment, clear=True):
                subprocess.run(["git", "init", "-q"], cwd=root, check=True)
                for name, text in ((".gitignore", "ignored\n"), ("tracked", ""), ("new file", ""), ("ignored", "")):
                    (root / name).write_text(text, encoding="utf-8")
                subprocess.run(["git", "add", "tracked"], cwd=root, check=True)
                self.assertEqual(sorted(gate.listed(root)), [".gitignore", "new file", "tracked"])


if __name__ == "__main__":
    unittest.main()
