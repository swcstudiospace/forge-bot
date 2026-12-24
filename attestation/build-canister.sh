#!/usr/bin/env bash
# Origin: wanda
# Build the attestation canister wasm. Run from the attestation/ directory.
set -euo pipefail
# F-48: never source an arbitrary host env file (/data/dev/env.sh was a
# supply-chain vector in CI/prod builds). Callers export vars explicitly.
# F-22: never honor an attacker-controlled CARGO_TARGET_DIR (could point
# at a pre-planted tree / symlink redirecting the deployed wasm); always
# build into the in-tree target dir and refuse symlinked artifacts.
cd "$(dirname "$0")"
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
  echo "build-canister.sh: CARGO_TARGET_DIR from the environment is refused; using in-tree target/" >&2
fi
CARGO_TARGET_DIR="$PWD/target"
export CARGO_TARGET_DIR
# F-1/F-42: refuse env that can redirect the compiler/rustc wrapper chain
# or the toolchain itself — a poisoned RUSTFLAGS/RUSTC_WRAPPER,
# RUSTUP_TOOLCHAIN, CARGO_BUILD_TARGET, per-target linker/rustflags, or a
# CARGO_HOME/RUSTUP_HOME pointing outside the invoking user's home
# produces arbitrary wasm that would then be deployed. Cargo.lock
# pinning alone does not cover a swapped toolchain/wrapper. PATH itself
# cannot be refused (it finds the tools), so the resolved tools are
# additionally refused when they live inside this tree, a temp dir, or
# ~/.local/bin, when they or ANY ancestor directory is
# group/world-writable, or when they or any ancestor is owned by
# anyone other than the invoking user or root — and the same checks
# run again on the canonical (symlink-resolved) paths. All of this
# happens BEFORE python3 is first trusted below (F-88).
for _v in RUSTFLAGS RUSTDOCFLAGS CARGO_ENCODED_RUSTFLAGS RUSTC RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER CARGO_BUILD_RUSTC CARGO_BUILD_RUSTC_WRAPPER CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER RUSTUP_TOOLCHAIN CARGO_BUILD_TARGET CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_LINKER CARGO_TARGET_WASM32_UNKNOWN_UNKNOWN_RUSTFLAGS LINKER CC CXX AR PYTHONPATH PYTHONHOME; do
  if [ -n "${!_v:-}" ]; then
    echo "build-canister.sh: ${_v} from the environment is refused (compiler/toolchain-redirection supply-chain risk); unset it and rebuild" >&2
    exit 1
  fi
done
unset _v
if env | grep -Eq '^CARGO_TARGET_[A-Za-z0-9_]+_(LINKER|RUSTFLAGS)='; then
  echo "build-canister.sh: per-target CARGO_TARGET_*_LINKER/RUSTFLAGS from the environment is refused (supply-chain risk); unset it and rebuild" >&2
  exit 1
fi
# F-76: validate HOME itself before deriving defaults from it — the
# old equality-to-${HOME}/.cargo check passed trivially with
# HOME=/tmp (CARGO_HOME=/tmp/.cargo), letting a poisoned /tmp
# toolchain produce the deployed wasm. HOME must be absolute, outside
# temp dirs and this tree, and not group/world-writable; the
# effective CARGO_HOME/RUSTUP_HOME (explicit or HOME-derived) must
# sit directly under it and likewise outside temp dirs.
case "${HOME:-}" in
  /*) ;;
  *) echo "build-canister.sh: HOME must be set to an absolute path; refusing to build" >&2; exit 1 ;;
esac
case "${HOME}/" in
  /tmp/*|/private/tmp/*|/var/tmp/*|/var/folders/*|"$PWD"/*)
    echo "build-canister.sh: HOME inside a temp dir or the workspace ($HOME) is refused (poisoned-toolchain risk); refusing to build" >&2; exit 1 ;;
esac
if [ -d "$HOME" ] && [ -n "$(find "$HOME" -maxdepth 0 -perm /022 2>/dev/null)" ]; then
  echo "build-canister.sh: HOME ($HOME) is group/world-writable; refusing to build (toolchain-tamper risk)" >&2; exit 1
fi
# F-88: HOME's ancestors count too — HOME=/tmpfoo/sub under a 0777
# /tmpfoo (0755 subdir) passed the check above while group/world
# members could swap the whole subtree. Walk to /.
_p="$HOME"
while :; do
  if [ -n "$(find "$_p" -maxdepth 0 -perm /022 2>/dev/null)" ]; then
    echo "build-canister.sh: HOME ($HOME) or an ancestor directory ($_p) is group/world-writable; refusing to build (toolchain-tamper risk)" >&2; exit 1
  fi
  [ "$_p" = "/" ] && break
  _p="$(dirname "$_p")"
done
unset _p
_effective_cargo_home="${CARGO_HOME:-${HOME}/.cargo}"
_effective_rustup_home="${RUSTUP_HOME:-${HOME}/.rustup}"
for _pair in "${_effective_cargo_home}|${HOME}/.cargo" "${_effective_rustup_home}|${HOME}/.rustup"; do
  _actual="${_pair%%|*}"; _expected="${_pair##*|}"
  case "${_actual}/" in
    /tmp/*|/private/tmp/*|/var/tmp/*|/var/folders/*|"$PWD"/*)
      echo "build-canister.sh: toolchain home inside a temp dir or the workspace ($_actual) is refused; refusing to build" >&2; exit 1 ;;
  esac
  if [ "$_actual" != "$_expected" ]; then
    echo "build-canister.sh: toolchain home outside the invoking user's home ($_actual != $_expected) is refused; unset it and rebuild" >&2; exit 1
  fi
  if [ -e "$_actual" ] && [ -n "$(find -L "$_actual" -maxdepth 0 -perm /022 2>/dev/null)" ]; then
    echo "build-canister.sh: toolchain home ($_actual) is group/world-writable; refusing to build" >&2; exit 1
  fi
done
unset _pair _actual _expected _effective_cargo_home _effective_rustup_home
# F-88: validate the tools BEFORE python3/cargo are trusted for
# anything. The old check ran after the TOML refusal (so an
# attacker-planted python3 judged its own config check), rejected
# only the tool file (/022) and its immediate parent (/002, world
# only — a 0775 parent with a 0755 other-owned file passed and could
# be swapped by group members), and never looked at symlink targets,
# other ancestors, or ownership. Now: no group/world-writable bit
# (/022) and no non-(user|root) owner on the file or ANY ancestor,
# on both the PATH-resolved and the canonical path.
_tool_uid="$(id -u)"
_refuse_unsafe_tool_path() {
  _tool_name="$1"; _tool_path="$2"
  case "$_tool_path/" in
    "$PWD"/*|/tmp/*|/private/tmp/*|/var/tmp/*|/var/folders/*|"${HOME}/.local/bin"/*)
      echo "build-canister.sh: $_tool_name resolves inside the workspace, a temp dir, or ~/.local/bin ($_tool_path); refusing to build" >&2; exit 1 ;;
  esac
  _p="$_tool_path"
  while :; do
    if [ -n "$(find -L "$_p" -maxdepth 0 -perm /022 2>/dev/null)" ]; then
      echo "build-canister.sh: $_tool_name ($_tool_path) or an ancestor directory ($_p) is group/world-writable; refusing to build" >&2; exit 1
    fi
    if [ -z "$(find -L "$_p" -maxdepth 0 \( -uid 0 -o -uid "$_tool_uid" \) -print 2>/dev/null)" ]; then
      echo "build-canister.sh: $_tool_name ($_tool_path) or an ancestor directory ($_p) is not owned by the invoking user or root; refusing to build" >&2; exit 1
    fi
    [ "$_p" = "/" ] && break
    _p="$(dirname "$_p")"
  done
}
for _tool in cargo rustc python3; do
  _resolved="$(command -v "$_tool" || true)"
  case "$_resolved" in
    /*) ;;
    *) echo "build-canister.sh: $_tool not resolved to an absolute path; refusing to build" >&2; exit 1 ;;
  esac
  _refuse_unsafe_tool_path "$_tool" "$_resolved"
done
unset _tool _resolved _p _tool_name _tool_path
# F-88: re-check on canonical paths with the now-validated python3 —
# a symlink in a safe-looking dir pointing into /tmp or a
# group-writable/other-owned tree passed every string check above.
if ! python3 -I - <<'PYEOF'
import os, shutil, stat, sys
uid = os.getuid()
pwd = os.getcwd()
temp_roots = ["/tmp", "/private/tmp", "/var/tmp", "/var/folders"]
home = os.environ.get("HOME", "")
local_bin = os.path.join(home, ".local", "bin") if home else ""
def under(path, root):
    if not root:
        return False
    try:
        return os.path.commonpath([path, root]) == root
    except ValueError:
        return False
def refuse(msg):
    sys.exit("build-canister.sh: " + msg + "; refusing to build")
def check_ancestors(path, label, check_owner):
    p = path
    while True:
        try:
            st = os.stat(p)
        except OSError:
            refuse("%s (%s) cannot be stat'ed" % (label, p))
        if st.st_mode & 0o022:
            refuse("%s (%s) or an ancestor directory is group/world-writable" % (label, p))
        if check_owner and st.st_uid not in (0, uid):
            refuse("%s (%s) or an ancestor directory is not owned by the invoking user or root" % (label, p))
        parent = os.path.dirname(p)
        if parent == p:
            break
        p = parent
def check_tool(name):
    resolved = shutil.which(name)
    if not resolved or not os.path.isabs(resolved):
        refuse("%s not resolved to an absolute path" % name)
    if not stat.S_ISREG(os.stat(resolved).st_mode):
        refuse("%s (%s) is not a regular file" % (name, resolved))
    roots = temp_roots + [pwd, local_bin, os.path.realpath(local_bin)]
    for candidate in (resolved, os.path.realpath(resolved)):
        for root in roots:
            if under(candidate, root):
                refuse("%s canonicalizes inside a temp dir, the workspace, or ~/.local/bin (%s)" % (name, candidate))
        check_ancestors(candidate, name, True)
for _t in ("cargo", "rustc", "python3"):
    check_tool(_t)
real_home = os.path.realpath(home)
for root in temp_roots + [pwd]:
    if under(real_home, root):
        refuse("HOME canonicalizes inside a temp dir or the workspace (%s)" % real_home)
check_ancestors(real_home, "HOME", False)
for env_name, suffix in (("CARGO_HOME", ".cargo"), ("RUSTUP_HOME", ".rustup")):
    eff = os.environ.get(env_name) or os.path.join(home, suffix)
    if os.path.realpath(eff) != os.path.join(real_home, suffix):
        refuse("%s canonicalizes outside the invoking user's home (%s)" % (env_name, eff))
PYEOF
then
  echo "build-canister.sh: canonical HOME/toolchain/tool path check failed (see above); refusing to build" >&2
  exit 1
fi
unset _tool_uid
unset -f _refuse_unsafe_tool_path
# F-42/F-58/F-59/F-66: refuse .cargo/config redirection
# (linker/rustc/rustflags/target) everywhere Cargo reads it: every
# ancestor of this tree up to /, plus $CARGO_HOME (default
# $HOME/.cargo) — checking only ./ and ../ missed both. Parse real
# TOML (tomllib) so quoted keys ("rustc-wrapper" = ...), dotted keys,
# and inline tables (build = { rustflags = [...] }) — all valid and
# deserialized identically by Cargo — cannot evade the check the way
# they evaded a line-anchored grep.
if ! command -v python3 >/dev/null 2>&1; then
  echo "build-canister.sh: python3 is required (no unsafe fallback); refusing to build" >&2
  exit 1
fi
_refuse_cargo_config() {
  [ -f "$1" ] || return 0
  if ! python3 -I - "$1" <<'PYEOF'
import re, sys
path = sys.argv[1]
raw = open(path, "rb").read()
text = raw.decode("utf-8", "replace")
# F-83: section-aware, not any-depth. Ban build-wiring keys only in the
# sections Cargo actually reads them as wiring ([build], and per-target
# linker/rustflags under [target.<triple>]), plus target-dir wherever
# it sets the output tree, and top-level [patch]/[source]/[net] and any
# proxy key (source replacement / patch / proxy can substitute crates
# or closures --locked does not cover). Unrelated nested keys named
# e.g. rustflags under a cfg table that Cargo does not read as build
# wiring for this target are not the concern; [build]/[target.*]
# wiring always is.
def walk(node, section=None, in_build=False):
    if isinstance(node, dict):
        for k, v in node.items():
            lk = k.lower()
            if section is None and lk in ("patch", "source", "net", "paths"):
                return True
            if lk == "proxy":
                return True
            if lk == "target-dir":
                return True
            if in_build and lk in ("linker", "rustc", "rustc-wrapper", "rustc-workspace-wrapper", "rustflags", "target"):
                return True
            if section == "target" and lk in ("linker", "rustflags", "rustc"):
                return True
            if section is None and lk in ("linker", "rustc", "rustc-wrapper", "rustc-workspace-wrapper", "rustflags"):
                return True
            child_section = lk if section is None else section
            if walk(v, child_section, in_build or lk == "build"):
                return True
    elif isinstance(node, list):
        return any(walk(v, section, in_build) for v in node)
    return False
try:
    import tomllib
except ModuleNotFoundError:
    # F-88: fail closed. The old regex fallback was evadable (quoted/
    # dotted keys, inline tables, whitespace tricks it did not cover)
    # while claiming "no unsafe fallback" — a python3 without tomllib
    # (<3.11) must refuse every config, not guess at it.
    sys.exit(1)
try:
    data = tomllib.loads(text)
except Exception:
    sys.exit(1)
if walk(data):
    sys.exit(1)
sys.exit(0)
PYEOF
  then
    echo "build-canister.sh: $1 sets a linker/rustc/rustflags/target redirection; refusing to build (supply-chain risk)" >&2
    exit 1
  fi
}
_cargo_home="${CARGO_HOME:-${HOME:-}/.cargo}"
for _cfg in "$_cargo_home/config" "$_cargo_home/config.toml"; do
  _refuse_cargo_config "$_cfg"
done
_dir="$PWD"
while :; do
  for _cfg in "$_dir/.cargo/config" "$_dir/.cargo/config.toml"; do
    _refuse_cargo_config "$_cfg"
  done
  if [ "$_dir" = "/" ]; then
    break
  fi
  _dir="$(dirname "$_dir")"
done
# F-46: rustup proxy also selects the toolchain from rust-toolchain.toml /
# rust-toolchain in the cwd or any ancestor — same redirection as the
# refused RUSTUP_TOOLCHAIN env var above. Refuse either file anywhere
# Cargo/rustup would read it (the same ancestor walk as .cargo/config).
_dir="$PWD"
while :; do
  for _tc in "$_dir/rust-toolchain.toml" "$_dir/rust-toolchain"; do
    if [ -e "$_tc" ] || [ -L "$_tc" ]; then
      echo "build-canister.sh: $_tc selects a toolchain (rustup proxy redirection); refusing to build (supply-chain risk)" >&2
      exit 1
    fi
  done
  if [ "$_dir" = "/" ]; then
    break
  fi
  _dir="$(dirname "$_dir")"
done
unset _cfg _tc _dir _cargo_home
unset -f _refuse_cargo_config
export CARGO_BUILD_TARGET=wasm32-unknown-unknown
# F-42/F-76/F-88: tool validation moved above the first python3 use
# (see _refuse_unsafe_tool_path + the canonical re-check); nothing
# here re-resolves or re-trusts PATH after the config check.
# F-12/F-27/F-43: disable globbing and never word-split $PWD. Validate
# ONLY the repo-local components below the attestation dir ("." and
# "target") through an O_NOFOLLOW descriptor walk, creating target/
# through the cwd dir_fd if absent — never mkdir from "/" and never
# pre-create cargo's release subdirs. System prefixes above $PWD may
# legitimately be symlinks (macOS /tmp->private/tmp, /home, Nix/Homebrew
# layouts); walking them O_NOFOLLOW refused every such host. Record
# (dev, ino) pre-build and re-validate by descriptor post-build.
set -f
if ! command -v python3 >/dev/null 2>&1; then
  echo "build-canister.sh: python3 is required (no unsafe fallback); refusing to build" >&2
  exit 1
fi
_VALIDATED_INODES="$(mktemp "${TMPDIR:-/tmp}/forge-build-inodes.XXXXXX")"
trap 'rm -f "$_VALIDATED_INODES"' EXIT
python3 -I - "$_VALIDATED_INODES" <<'PYEOF'
import os, sys
out = sys.argv[1]
fd = os.open(".", os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
records = []
try:
    st = os.fstat(fd)
    records.append("%s %d %d" % (os.fsencode(".").hex(), st.st_dev, st.st_ino))
    try:
        os.mkdir("target", 0o755, dir_fd=fd)
    except FileExistsError:
        pass
    nfd = os.open("target", os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0), dir_fd=fd)
    try:
        st = os.fstat(nfd)
        records.append("%s %d %d" % (os.fsencode("target").hex(), st.st_dev, st.st_ino))
    finally:
        os.close(nfd)
finally:
    os.close(fd)
with open(out, "w") as f:
    f.write("\n".join(records) + "\n")
PYEOF
cargo build --locked --target wasm32-unknown-unknown --release -p forge-attestation-canister
python3 -I - "$_VALIDATED_INODES" <<'PYEOF'
import os, sys
expected_path = sys.argv[1]
want = []
for line in open(expected_path):
    if not line.strip():
        continue
    hx, d, i = line.split()
    want.append((os.fsdecode(bytes.fromhex(hx)), int(d), int(i)))
# Cargo created wasm32-unknown-unknown/release during the build; walk
# repo-local components from "." (never from "/") and require the
# pre-build "."/"target" inodes unchanged. The release subdirs are
# required to be real directories (O_NOFOLLOW open), not symlinks.
parts = ["target", "wasm32-unknown-unknown", "release"]
fd = os.open(".", os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
seen = [want[0]]
try:
    for p in parts:
        nfd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0), dir_fd=fd)
        st = os.fstat(nfd)
        seen.append((p, st.st_dev, st.st_ino))
        os.close(fd)
        fd = nfd
finally:
    os.close(fd)
if seen[:2] != want:
    sys.exit("build-canister.sh: target prefix inode changed during build (possible symlink swap); refusing to deploy")
PYEOF
WASM_SRC="$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/forge_attestation_canister.wasm"
# F-25: pathname checks (-L) before use are TOCTOU-racy — a symlink swapped
# in after the check would be followed by cp. Re-check after the build,
# then copy through a no-follow (O_NOFOLLOW) open of every repo-local path
# component into a temp file atomically renamed over the destination, so
# neither a swapped source nor a pre-planted symlinked destination is
# ever followed. Fallback verifies digests instead.
if [ -L "$CARGO_TARGET_DIR" ] || [ -L "$WASM_SRC" ]; then
  echo "build-canister.sh: target dir or wasm artifact is a symlink; refusing to deploy it" >&2
  exit 1
fi
if command -v python3 >/dev/null 2>&1; then
  python3 -I - ./forge-attestation.wasm <<'PYEOF'
import hashlib, os, secrets, stat, sys
dest = sys.argv[1]
def open_no_follow(parts, flags):
    # F-43: start at "." (the attestation dir), never at "/" — system
    # prefixes above $PWD may legitimately be symlinks.
    fd = os.open(".", os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
    try:
        for p in parts:
            if p in ("", "."):
                continue
            nfd = os.open(p, flags, dir_fd=fd)
            os.close(fd)
            fd = nfd
        return fd
    except BaseException:
        os.close(fd)
        raise
parts = ["target", "wasm32-unknown-unknown", "release"]
dir_fd = open_no_follow(parts, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
try:
    src_fd = os.open("forge_attestation_canister.wasm", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
finally:
    os.close(dir_fd)
try:
    if not stat.S_ISREG(os.fstat(src_fd).st_mode):
        sys.exit("build-canister.sh: wasm artifact is not a regular file; refusing")
    # F-19: pin the destination directory ("." — the attestation dir)
    # so a swapped/symlinked dest directory cannot redirect the tmp
    # file or the rename.
    dest_base = os.path.basename(os.path.abspath(dest))
    ddir_fd = open_no_follow([], os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
    try:
        # F-1: unpredictable tmp name (128-bit random), never pid-only —
        # a pre-planted predictable name in a shared dir caused DoS.
        tmp = dest_base + ".tmp." + secrets.token_hex(16)
        h = hashlib.sha256()
        # F-6 (round-2): sequential opens (no multi-item with). Transfer
        # src_fd ownership to the file object BEFORE opening tmp, so a
        # tmp-open failure cannot double-close src_fd in finally.
        src = os.fdopen(src_fd, "rb")
        src_fd = None
        tmp_fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=ddir_fd)
        try:
            out = os.fdopen(tmp_fd, "wb")
        except BaseException:
            os.close(tmp_fd)
            src.close()
            raise
        with src, out:
            while True:
                b = src.read(65536)
                if not b:
                    break
                h.update(b)
                out.write(b)
            out.flush()
            os.fsync(out.fileno())
        # F-1: pinned-hash check when caller supplies one (supply-chain
        # pinning); refuse to deploy a wasm whose hash differs.
        expected = os.environ.get("FORGE_ATTESTATION_WASM_SHA256", "").strip().lower()
        if expected and expected != h.hexdigest():
            os.remove(tmp, dir_fd=ddir_fd)
            sys.exit("build-canister.sh: wasm sha256 does not match FORGE_ATTESTATION_WASM_SHA256 pin; refusing to deploy")
        os.replace(tmp, dest_base, src_dir_fd=ddir_fd, dst_dir_fd=ddir_fd)
    finally:
        os.close(ddir_fd)
    print(h.hexdigest() + "  " + dest)
finally:
    if src_fd is not None:
        os.close(src_fd)
PYEOF
else
  # F-5: refuse to build without python3. A shell fallback would read
  # the source by pathname (`cat -- "$WASM_SRC"` follows whatever
  # symlink sits there at cat time) and pathname-based PRE/POST
  # sha256sum checks can be swapped back between checks, so the
  # O_NOFOLLOW guarantee cannot be upheld on the read side. Fail
  # closed instead of silently downgrading.
  echo "build-canister.sh: python3 is required (no unsafe fallback); refusing to build" >&2
  exit 1
fi
ls -la ./forge-attestation.wasm
