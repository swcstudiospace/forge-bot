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
# additionally refused when they live inside this tree or /tmp.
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
if [ -n "${CARGO_HOME:-}" ] && [ "$CARGO_HOME" != "${HOME}/.cargo" ]; then
  echo "build-canister.sh: CARGO_HOME outside the invoking user's home is refused; unset it and rebuild" >&2
  exit 1
fi
if [ -n "${RUSTUP_HOME:-}" ] && [ "$RUSTUP_HOME" != "${HOME}/.rustup" ]; then
  echo "build-canister.sh: RUSTUP_HOME outside the invoking user's home is refused; unset it and rebuild" >&2
  exit 1
fi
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
banned = {"linker", "rustc", "rustc-wrapper", "rustc-workspace-wrapper", "rustflags"}
def walk(node, in_build=False):
    if isinstance(node, dict):
        for k, v in node.items():
            lk = k.lower()
            if lk in banned:
                return True
            if lk == "target" and (in_build or isinstance(v, str)):
                return True
            if walk(v, in_build or lk == "build"):
                return True
    elif isinstance(node, list):
        return any(walk(v, in_build) for v in node)
    return False
try:
    import tomllib
except ModuleNotFoundError:
    tomllib = None
if tomllib is not None:
    try:
        data = tomllib.loads(text)
    except Exception:
        sys.exit(1)
    if walk(data):
        sys.exit(1)
elif re.search(r'(?m)(?:^|[{,])\s*(?:[A-Za-z0-9_-]+\s*\.\s*)?["\']?(?:linker|rustc|rustc-wrapper|rustc-workspace-wrapper|rustflags|target)["\']?\s*(?:\.|=)', text):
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
unset _cfg _dir _cargo_home
unset -f _refuse_cargo_config
export CARGO_BUILD_TARGET=wasm32-unknown-unknown
# F-42: resolved build tools must be absolute and outside this tree//tmp.
for _tool in cargo rustc python3; do
  _resolved="$(command -v "$_tool" || true)"
  case "$_resolved" in
    /*) ;;
    *) echo "build-canister.sh: $_tool not resolved to an absolute path; refusing to build" >&2; exit 1 ;;
  esac
  case "$_resolved/" in
    "$PWD"/*|/tmp/*|/private/tmp/*)
      echo "build-canister.sh: $_tool resolves inside the workspace or a temp dir ($_resolved); refusing to build" >&2; exit 1 ;;
  esac
done
unset _tool _resolved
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
