#!/usr/bin/env python3
# Origin: wanda
"""Fail when a source file has no recorded origin, or is ported from a source not cleared for it.

Every code file says where it came from in a comment among its first five lines:

    Origin: wanda                  written here
    Origin: <source>:<path>        ported from <path> of a source in sources.toml

The gate fails closed: a code file without that line, or one it cannot read, is an error. Every
file is code unless its suffix, in any case, or its name is on the short list of data files, and
a script that starts with `#!` is code whatever it is called.

It checks what a file declares, not where its text really came from: review has to catch a port
declared as `wanda`. With `--cleared`, only sources in that manifest (the base branch's) may be
ported from, on that manifest's terms, so one change cannot clear a source and take from it.
"""

from __future__ import annotations

import re
import subprocess
import sys
import tomllib
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parent.parent
# A list of what is not code, so that a new kind of file is checked until someone decides otherwise.
NOT_CODE = frozenset(
    {
        ".gif",
        ".ico",
        ".jpeg",
        ".jpg",
        ".json",
        ".jsonl",
        ".lock",
        ".md",
        ".mod",
        ".png",
        ".sum",
        ".svg",
        ".toml",
        ".webp",
    }
)
# Data files that have no suffix.
NOT_CODE_NAMES = frozenset(
    {
        ".bazelignore",
        ".bazelversion",
        ".editorconfig",
        ".gitattributes",
        ".gitignore",
        "CODEOWNERS",
        "LICENSE",
        "NOTICE",
        "RATTLE_COMMIT",
    }
)
# Read by the build from the workspace itself, so a committed one would run in CI.
PER_HOST = frozenset({"user.bazelrc", "local", ".rattle"})
HEAD_LINES = 5
ORIGIN = re.compile(r"^\s*(?:#|//!?|--|%%?)\s*Origin:\s*(\S+)\s*$")
COMMIT = re.compile(r"[0-9a-f]{40}")


def is_inside(path: str) -> bool:
    """Whether this names something below a source's root."""
    pure = PurePosixPath(path)
    return bool(pure.parts) and not pure.is_absolute() and ".." not in pure.parts


def load_sources(text: str) -> tuple[dict[str, dict], list[str]]:
    """The manifest, and what is wrong with it."""
    sources = tomllib.loads(text)
    errors: list[str] = []
    for name, source in sources.items():
        if not isinstance(source, dict):
            errors.append(f"sources.toml: {name}: not a table")
            continue
        if not str(source.get("url", "")).startswith("https://"):
            errors.append(f"sources.toml: {name}: url is not https")
        if not COMMIT.fullmatch(str(source.get("commit", ""))):
            errors.append(f"sources.toml: {name}: commit is not a full 40-digit hash")
        if source.get("use") not in ("code", "ideas"):
            errors.append(f"sources.toml: {name}: use is neither 'code' nor 'ideas'")
        if not source.get("licence"):
            errors.append(f"sources.toml: {name}: no licence")
        elif source["licence"] == "NONE" and source.get("use") != "ideas":
            errors.append(f"sources.toml: {name}: no licence, so its use must be 'ideas'")
        # Last, so that a source with a broken exclusion list can be ported from by no file.
        excluded = source.get("excluded", [])
        if not isinstance(excluded, list) or not all(isinstance(item, str) and is_inside(item) for item in excluded):
            errors.append(f"sources.toml: {name}: excluded is not a list of paths")
            source["use"] = "refused"
    return sources, errors


def is_code(path: Path) -> bool:
    if path.suffix.lower() not in NOT_CODE and path.name not in NOT_CODE_NAMES:
        return True
    with path.open("rb") as file:
        return file.read(2) == b"#!"


def origin_of(text: str) -> str | None:
    for line in text.split("\n", HEAD_LINES)[:HEAD_LINES]:
        if found := ORIGIN.match(line):
            return found[1]
    return None


def names_url(notice: str, url: str) -> bool:
    """Whether the URL stands in the notice as a whole word, not as the start of a longer one."""
    return any(word.lstrip("(<[\"'").rstrip(".,;:)>]\"'/") == url.rstrip("/") for word in notice.split())


def check_origin(origin: str, sources: dict[str, dict], notice: str) -> str | None:
    """Why this origin is not allowed, or None."""
    if origin == "wanda":
        return None
    name, _, path = origin.partition(":")
    source = sources.get(name)
    if not isinstance(source, dict):
        return f"unknown source {name!r}"
    if source.get("use") != "code":
        return f"{name} is cleared for ideas only, not for ported files"
    if not is_inside(path):
        return f"{name}: give the path of the ported file inside the source"
    for excluded in source.get("excluded", []):
        if PurePosixPath(path).is_relative_to(excluded):
            return f"{name}: {excluded} is excluded from porting"
    if not names_url(notice, str(source.get("url"))):
        return f"{name} is not named in NOTICE"
    return None


def check(root: Path, names: list[str], cleared: str | None = None) -> list[str]:
    sources, errors = load_sources((root / "sources.toml").read_text(encoding="utf-8"))
    if cleared is not None:
        base, _ = load_sources(cleared)
        # The base's entry decides, so a change cannot loosen a source and port from it at once.
        sources = {name: base[name] for name in sources if name in base}
    notice_path = root / "NOTICE"
    notice = notice_path.read_text(encoding="utf-8") if notice_path.is_file() else ""
    for name in names:
        path = root / name
        if PurePosixPath(name).parts[0] in PER_HOST:
            errors.append(f"{name}: a per-host file must not be committed")
            continue
        if not path.is_file():
            errors.append(f"{name!r}: listed by git but not a readable file")
            continue
        if not is_code(path):
            continue
        origin = origin_of(path.read_text(encoding="utf-8", errors="replace"))
        if origin is None:
            errors.append(f"{name}: no 'Origin:' comment in its first {HEAD_LINES} lines")
        elif reason := check_origin(origin, sources, notice):
            errors.append(f"{name}: {reason}")
    return errors


def listed(root: Path) -> list[str]:
    """Only what git would publish: tracked files and new ones it does not ignore."""
    output = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
        cwd=root,
        check=True,
        capture_output=True,
    ).stdout.decode()
    return [name for name in output.split("\0") if name]


def main(arguments: list[str]) -> int:
    if arguments and (len(arguments) != 2 or arguments[0] != "--cleared"):
        print("usage: check_provenance.py [--cleared SOURCES.toml]")
        return 2
    cleared = Path(arguments[1]).read_text(encoding="utf-8") if arguments else None
    errors = check(ROOT, listed(ROOT), cleared)
    for error in errors:
        print(error)
    print("provenance check:", "FAIL" if errors else "ok")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
