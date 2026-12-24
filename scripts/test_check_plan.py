# Origin: wanda
"""Tests for check_plan.py. Run with `python3 -I scripts/test_check_plan.py`."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SPEC = importlib.util.spec_from_file_location("gate", Path(__file__).with_name("check_plan.py"))
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)

REQUIREMENTS = """
- [ ] **AB-01**: one
- [x] **AB-02**: two

| AB-01 | 1 |
| AB-02 | 2 |
"""
ROADMAP = """
#### Phase 1: First
**Depends on**: nothing
**Requirements**: [AB-01]

#### Phase 2: Second
**Depends on**: Phase 1
**Requirements**: [AB-02]
"""
PLAN = {".planning/REQUIREMENTS.md": REQUIREMENTS, ".planning/ROADMAP.md": ROADMAP}


class Repository(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "repository"
        self.root.mkdir()
        self.names: list[str] = []
        for patch in (
            mock.patch.object(gate, "ROOT", self.root),
            mock.patch.object(gate, "files", lambda: [self.root / name for name in self.names]),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def write(self, files: dict[str, str]) -> None:
        for name, text in files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
            self.names.append(name)


class Traceability(Repository):
    def errors(self, requirements: str = REQUIREMENTS, roadmap: str = ROADMAP) -> list[str]:
        self.write({".planning/REQUIREMENTS.md": requirements, ".planning/ROADMAP.md": roadmap})
        return gate.traceability()

    def test_a_consistent_plan_passes(self) -> None:
        self.assertEqual(self.errors(), [])

    def test_an_inconsistent_plan_is_reported(self) -> None:
        for requirements, roadmap, because in (
            (REQUIREMENTS.replace("| AB-02 | 2 |", "| AB-02 | 1 |"), ROADMAP, "!= traceability"),
            (REQUIREMENTS, ROADMAP.replace("[AB-02]", "[AB-03]"), "AB-03: used but not defined"),
            (REQUIREMENTS + "- [ ] **AB-01**: again\n", ROADMAP, "defined twice"),
            (REQUIREMENTS, ROADMAP.replace("nothing", "Phase 2"), "depends on later phase 2"),
            (REQUIREMENTS, ROADMAP.replace("Phase 2: ", "Phase 3: "), "not continuous"),
            (REQUIREMENTS, ROADMAP.replace("**Depends on**: Phase 1\n", ""), "missing Requirements"),
        ):
            with self.subTest(because):
                found = self.errors(requirements, roadmap)
                self.assertTrue(any(because in error for error in found), found)

    def test_a_malformed_phase_heading_is_an_error_not_a_crash(self) -> None:
        for heading in ("Phase 2 - Second", "Phase two: Second"):
            with self.subTest(heading):
                found = self.errors(roadmap=ROADMAP.replace("Phase 2: Second", heading))
                self.assertTrue(any("phase heading" in error and heading[6:] in error for error in found), found)


class Required(Repository):
    def test_each_required_file_must_exist(self) -> None:
        self.assertEqual(len(gate.required_files()), 4)
        self.write(dict.fromkeys(("LICENSE", "NOTICE", "SECURITY.md"), "x\n"))
        self.assertEqual(gate.required_files(), [".github/CODEOWNERS: required file is missing"])
        self.write({".github/CODEOWNERS": "x\n"})
        self.assertEqual(gate.required_files(), [])


class Links(Repository):
    def errors(self, text: str) -> list[str]:
        self.write(
            {
                "docs/a.md": text,
                "docs/b (1).md": "",
                "docs/c(2).md": "",
                "docs/d.md": '# The `run_id`, and more!\n## Twice\n## Twice\n<a name="here"></a>\n'
                "```\n# Not a heading\n```\n",
            }
        )
        return gate.broken_links(self.root / "docs/a.md", text)

    def test_links_that_resolve_pass(self) -> None:
        for text in (
            '[x](d.md "title")',
            "[x](d.md 'title')",
            "[x](<b (1).md>)",
            "[x](b%20(1).md)",
            "[x](c(2).md)",
            "[x](/docs/d.md)",
            "[x](../docs)",
            "[x](d.md#the-run_id-and-more)",
            "[x](d.md#twice-1)",
            "[x](d.md#here)",
            "# Own heading\n[x](#own-heading)",
            "[x]: d.md",
            "[x](https://example.invalid/gone.md) [y](mailto:nobody)",
            "```\n[x](gone.md)\n```",
            "~~~~\n~~~\n[x](gone.md)\n~~~~",
            "`[x](gone.md)`",
            "[^note]: gone.md",
        ):
            with self.subTest(text):
                self.assertEqual(self.errors(text), [])

    def test_broken_links_are_reported(self) -> None:
        for text, because in (
            ('[x](gone.md "title")', "broken link gone.md"),
            ("[x](<gone (1).md>)", "broken link gone (1).md"),
            ("[x]: gone.md", "broken link gone.md"),
            ('[x]: <gone.md> "title"', "broken link gone.md"),
            ("```\ncode\n```\n[`x`](gone.md)", "broken link gone.md"),
            ("[x](../..)", "broken link ../.."),
            ("[x](#gone)", "broken anchor #gone"),
            ("[x](d.md#gone)", "broken anchor d.md#gone"),
            ("[x](d.md#twice-2)", "broken anchor d.md#twice-2"),
            ("[x](d.md#not-a-heading)", "broken anchor d.md#not-a-heading"),
        ):
            with self.subTest(text):
                self.assertEqual(self.errors(text), [because])


# The samples are put together here, so that the gate does not find them in this file.
def address(*octets: int) -> str:
    return ".".join(map(str, octets))


def mail(domain: str) -> str:
    return "someone" + "@" + domain


class Secrets(Repository):
    def test_secrets_are_found(self) -> None:
        for sample in (
            "gh" + "p_" + "a" * 20,
            "github" + "_pat_" + "a" * 20,
            "sk" + "-ant-" + "a" * 20,
            "sk" + "-" + "a" * 20,
            "BEGIN " + "RSA PRIVATE KEY",
        ):
            with self.subTest(sample[:8]):
                self.assertIsNotNone(gate.SECRET.search(sample))
        self.assertIsNone(gate.SECRET.search("sk" + "-short"))

    def test_private_details(self) -> None:
        for sample, found in (
            (address(10, 0, 0, 1), True),
            (f"({address(192, 168, 1, 255)}).", True),
            (address(127, 0, 0, 1), False),
            (address(0, 0, 0, 0), False),
            (address(256, 1, 1, 1), False),
            (address(1, 2, 3, 4, 5), False),
            ("v" + address(1, 2, 3, 4), False),
            ("host" + ".ts" + ".net", True),
            (mail("example.org"), True),
            (mail("users.noreply.github.com"), False),
            (mail("anthropic.com"), False),
        ):
            with self.subTest(sample):
                self.assertEqual(gate.PRIVATE.search(sample) is not None, found)

    def test_registry_versions_in_the_lockfile_are_not_addresses(self) -> None:
        text = f"/modules/name/{address(1, 2, 3, 4)}/MODULE.bazel"
        self.write({"MODULE.bazel.lock": text, "other": text})
        self.assertEqual(len(gate.links_and_secrets()), 1)

    def test_a_listed_file_that_is_missing_is_refused(self) -> None:
        self.names.append("gone")
        self.assertIn("not a readable file", gate.links_and_secrets()[0])


class Main(Repository):
    def run_main(self) -> tuple[int, str]:
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            status = gate.main()
        return status, output.getvalue()

    def test_the_exit_status_says_whether_the_check_passed(self) -> None:
        self.write(PLAN | dict.fromkeys(gate.REQUIRED, "x\n"))
        self.assertEqual(self.run_main(), (0, "plan check: ok\n"))
        (self.root / "LICENSE").unlink()
        self.names.remove("LICENSE")
        status, output = self.run_main()
        self.assertEqual(status, 1)
        self.assertIn("LICENSE: required file is missing", output)
        self.assertIn("plan check: FAIL", output)


if __name__ == "__main__":
    unittest.main()
