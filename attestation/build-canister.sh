#!/usr/bin/env bash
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
if [ -L "$CARGO_TARGET_DIR" ]; then
  echo "build-canister.sh: target dir is a symlink; refusing to build" >&2
  exit 1
fi
# F-34 (round-3): refuse symlinked $PWD prefix components BEFORE cargo
# builds into them — cargo itself follows a symlinked target prefix, so
# checking only after the build leaves build inputs (and the wasm cargo
# wrote there) outside the O_NOFOLLOW guarantee. Walk each existing
# prefix component of $PWD now and fail closed on any symlink.
_prefix=""
_old_ifs="$IFS"; IFS='/'
for _part in $PWD; do
  [ -z "$_part" ] && continue
  _prefix="$_prefix/$_part"
  if [ -L "$_prefix" ]; then
    echo "build-canister.sh: symlinked path prefix component $_prefix; refusing to build" >&2
    exit 1
  fi
done
IFS="$_old_ifs"
cargo build --locked --target wasm32-unknown-unknown --release -p forge-attestation-canister
WASM_SRC="$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/forge_attestation_canister.wasm"
# F-25: pathname checks (-L) before use are TOCTOU-racy — a symlink swapped
# in after the check would be followed by cp. Re-check after the build,
# then copy through a no-follow (O_NOFOLLOW) open of every path component
# (target dir included) into a temp file that is atomically renamed over
# the destination, so neither a swapped source nor a pre-planted symlinked
# destination is ever followed. Fallback verifies digests instead.
if [ -L "$CARGO_TARGET_DIR" ] || [ -L "$WASM_SRC" ]; then
  echo "build-canister.sh: target dir or wasm artifact is a symlink; refusing to deploy it" >&2
  exit 1
fi
if command -v python3 >/dev/null 2>&1; then
  python3 - "$CARGO_TARGET_DIR" ./forge-attestation.wasm <<'PYEOF'
import hashlib, os, stat, sys
target, dest = sys.argv[1], sys.argv[2]
def open_no_follow(parts, flags):
    fd = os.open("/", os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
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
# F-20: never realpath — resolving symlinked prefix components (e.g.
# a planted /home symlink) before the walk follows the redirect the
# O_NOFOLLOW walk exists to refuse. abspath normalizes "." / ".."
# without resolving symlinks, so any symlinked component (prefix
# included) fails the O_NOFOLLOW open below and is refused.
parts = os.path.abspath(target).split(os.sep) + ["wasm32-unknown-unknown", "release"]
dir_fd = open_no_follow(parts, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
try:
    src_fd = os.open("forge_attestation_canister.wasm", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
finally:
    os.close(dir_fd)
try:
    if not stat.S_ISREG(os.fstat(src_fd).st_mode):
        sys.exit("build-canister.sh: wasm artifact is not a regular file; refusing")
    # F-19: pin the destination directory with a per-component
    # O_NOFOLLOW walk (like the source side) so a swapped/symlinked
    # dest directory cannot redirect the tmp file or the rename.
    dest_abs = os.path.abspath(dest)
    dest_dir_parts = dest_abs.split(os.sep)[:-1]
    dest_base = dest_abs.split(os.sep)[-1]
    ddir_fd = open_no_follow(dest_dir_parts, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
    try:
        tmp = dest_base + ".tmp.%d" % os.getpid()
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
