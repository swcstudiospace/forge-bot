#!/usr/bin/env python3
# Origin: wanda
"""Fail when the plan is inconsistent: required files, requirement traceability, links, secrets."""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parent.parent
# What a public repository has to state: its licence and notices, where to report, who reviews.
REQUIRED = ("LICENSE", "NOTICE", "SECURITY.md", ".github/CODEOWNERS")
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
# A link destination is <bracketed>, or has no space and at most one level of parentheses.
TARGET = r"<[^<>\n]*>|(?:[^\s()]|\([^\s()]*\))+"
INLINE_LINK = re.compile(rf"\]\([ \t]*\n?[ \t]*({TARGET})")
REFERENCE_LINK = re.compile(
    rf"""^ {{0,3}}\[(?!\^)[^\]\n]+\]:[ \t]*({TARGET})(?:[ \t]+(?:"[^"\n]*"|'[^'\n]*'|\([^()\n]*\)))?[ \t]*$""",
    re.M,
)
SCHEME = re.compile(r"[A-Za-z][A-Za-z0-9+.-]+:|//")
FENCE = re.compile(r"[ \t]*(`{3,}(?=[^`]*$)|~{3,})(.*)")
CODE_SPAN = re.compile(r"(?<!`)(`+)(?!`)(?:(?!\n[ \t]*\n).)+?(?<!`)\1(?!`)", re.S)
HEADING = re.compile(r"^ {0,3}#{1,6}[ \t]+(.*?)(?:[ \t]+#+)?[ \t]*$|^([^#\s].*)\n {0,3}(?:=+|-+)[ \t]*$", re.M)
HTML_ANCHOR = re.compile(r"""<a\s[^>]*?\b(?:id|name)=["']([^"']+)""")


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
        heading = re.match(r"(\d+):", block)
        if not heading:
            title = block.split("\n", 1)[0]
            errors.append(f"phase heading is not '#### Phase N: name': {title!r}")
            continue
        number = int(heading[1])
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
    listed = (
        subprocess.run(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            cwd=ROOT,
            check=True,
            capture_output=True,
        )
        .stdout.decode()
        .split("\0")
    )
    return [ROOT / name for name in listed if name]


def required_files() -> list[str]:
    return [f"{name}: required file is missing" for name in REQUIRED if not (ROOT / name).is_file()]


def outside_fences(text: str) -> str:
    """The Markdown with its fenced code blocks blanked: nothing in them is a link or a heading."""
    kept: list[str] = []
    fence = ""
    for line in text.split("\n"):
        found = FENCE.match(line)
        if fence:
            if found and found[1].startswith(fence) and not found[2].strip():
                fence = ""
            kept.append("")
        elif found:
            fence = found[1]
            kept.append("")
        else:
            kept.append(line)
    return "\n".join(kept)


def anchors(text: str) -> set[str]:
    """The fragments that GitHub gives this Markdown: heading slugs and explicit HTML anchors."""
    body = outside_fences(text)
    found = set(HTML_ANCHOR.findall(body))
    seen: dict[str, int] = {}
    for atx, setext in HEADING.findall(body):
        title = re.sub(r"!?\[([^\]]*)\]\([^)]*\)|<[^>]*>", r"\1", atx or setext)
        slug = re.sub(r"[^\w\- ]", "", title.strip().lower()).replace(" ", "-")
        count = seen.get(slug, 0)
        seen[slug] = count + 1
        found.add(f"{slug}-{count}" if count else slug)
    return found


def broken_links(path: Path, text: str) -> list[str]:
    """What is wrong with the links of one Markdown file."""
    body = CODE_SPAN.sub("", outside_fences(text))
    errors: list[str] = []
    for target in INLINE_LINK.findall(body) + REFERENCE_LINK.findall(body):
        target = target.removeprefix("<").removesuffix(">")
        if SCHEME.match(target):
            continue
        file, _, anchor = target.partition("#")
        file = unquote(file)
        if not file:
            destination = path
        elif file.startswith("/"):
            # GitHub reads a leading slash as the root of the repository.
            destination = ROOT / file.lstrip("/")
        else:
            destination = path.parent / file
        if not destination.resolve().is_relative_to(ROOT.resolve()) or not destination.exists():
            errors.append(f"broken link {target}")
        elif (
            anchor
            and destination.suffix.lower() == ".md"
            and unquote(anchor) not in anchors(destination.read_text(encoding="utf-8", errors="replace"))
        ):
            errors.append(f"broken anchor {target}")
    return errors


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
            errors += [f"{name}: {error}" for error in broken_links(path, text)]
    return errors


def main() -> int:
    errors = required_files() + traceability() + links_and_secrets()
    for error in errors:
        print(error)
    print("plan check:", "FAIL" if errors else "ok")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
