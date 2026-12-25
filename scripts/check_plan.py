#!/usr/bin/env python3
# Origin: wanda
"""Fail when the plan is inconsistent: requirement traceability, links, secrets."""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SECRET = re.compile(
    r"gh[pousr]_[A-Za-z0-9]{20}|github_pat_[A-Za-z0-9_]{20}"
    r"|sk-(?:ant|proj|svcacct|or-v1)-[A-Za-z0-9_-]{20}|sk-[A-Za-z0-9]{20}"
    r"|BEGIN [A-Z ]*PRIVATE KEY"
)
OCTET = r"(?:25[0-5]|2[0-4]\d|1?\d?\d)"
PRIVATE = re.compile(
    # Tailnet host names, any non-loopback IPv4 address, any personal e-mail address.
    r"[a-z0-9-]+\.ts\.net"
    rf"|(?<![\w.])(?!127\.(?:{OCTET}\.){{2}}{OCTET}(?!\d)|0\.0\.0\.0(?!\d))(?:{OCTET}\.){{3}}{OCTET}(?!\w|\.\d)"
    r"|[\w.+-]+@(?!users\.noreply\.github\.com\b|anthropic\.com\b)(?:[\w-]+\.)+[A-Za-z]{2,}\b"
)
REGISTRY_MODULE = re.compile(r"/modules/[A-Za-z0-9_.+-]+/[0-9][A-Za-z0-9_.+-]*/")
LINK = re.compile(r"\]\((?!https?:|mailto:|#)([^)#]+)")


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


def traceability() -> list[str]:
    requirements = read(".planning/REQUIREMENTS.md")
    roadmap = read(".planning/ROADMAP.md")
    defined = re.findall(r"^- \[[ x]\] \*\*([A-Z]+-\d+)\*\*", requirements, re.M)
    traced: dict[str, list[int]] = {}
    for ids, phase in re.findall(r"^\| ((?:[A-Z]+-\d+(?:, )?)+) \| (\d+) \|", requirements, re.M):
        for item in ids.split(", "):
            traced.setdefault(item, []).append(int(phase))

    planned: dict[str, list[int]] = {}
    errors: list[str] = []
    numbers: list[int] = []
    for block in re.split(r"^#### Phase ", roadmap, flags=re.M)[1:]:
        number = int(block.split(":", 1)[0])
        numbers.append(number)
        found = re.search(r"\*\*Requirements\*\*: \[(.*?)\]", block)
        depends = re.search(r"\*\*Depends on\*\*: (.*)", block)
        if not found or not depends:
            errors.append(f"phase {number}: missing Requirements or Depends on")
            continue
        for item in found.group(1).split(", "):
            planned.setdefault(item, []).append(number)
        errors += [
            f"phase {number}: depends on later phase {other}"
            for other in map(int, re.findall(r"Phase (\d+)", depends.group(1)))
            if other >= number
        ]

    if numbers != list(range(1, len(numbers) + 1)):
        errors.append(f"phase numbers are not continuous: {numbers}")
    errors += [f"{item}: defined twice" for item in {i for i in defined if defined.count(i) > 1}]
    for item in sorted(set(defined) | set(traced) | set(planned)):
        if item not in defined:
            errors.append(f"{item}: used but not defined")
        elif len(planned.get(item, [])) != 1 or traced.get(item) != planned.get(item):
            errors.append(f"{item}: roadmap {planned.get(item)} != traceability {traced.get(item)}")
    return errors


def files() -> list[Path]:
    """Only what git would publish: tracked files and new ones it does not ignore."""
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        cwd=ROOT, check=True, capture_output=True,
    ).stdout.decode().split("\0")
    return [ROOT / name for name in listed if name]


def links_and_secrets() -> list[str]:
    errors: list[str] = []
    for path in files():
        name = path.relative_to(ROOT)
        if not path.is_file():
            # Fail closed: a listed file that cannot be read has not been scanned.
            errors.append(f"{str(name)!r}: listed by git but not a readable file")
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        if SECRET.search(text):
            errors.append(f"{name}: looks like it holds a secret")
        if str(name) == "MODULE.bazel.lock":
            # Registry paths hold module versions, which can look like IP addresses.
            text = REGISTRY_MODULE.sub("/modules/", text)
        errors += [f"{name}: private detail {found!r}" for found in PRIVATE.findall(text)]
        if path.suffix == ".md":
            errors += [
                f"{name}: broken link {target}"
                for target in LINK.findall(text)
                if not (path.parent / target).exists()
            ]
    return errors


def main() -> int:
    errors = traceability() + links_and_secrets()
    for error in errors:
        print(error)
    print("plan check:", "FAIL" if errors else "ok")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
