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
# F-1: refuse env that can redirect the compiler/rustc wrapper chain —
# a poisoned RUSTFLAGS/RUSTC_WRAPPER/CARGO_ENCODED_RUSTFLAGS produces
# arbitrary wasm that would then be deployed. Cargo.lock pinning alone
# does not cover a swapped toolchain/wrapper.
for _v in RUSTFLAGS RUSTDOCFLAGS CARGO_ENCODED_RUSTFLAGS RUSTC RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER CARGO_BUILD_RUSTC CARGO_BUILD_RUSTC_WRAPPER; do
  if [ -n "${!_v:-}" ]; then
    echo "build-canister.sh: ${_v} from the environment is refused (compiler-redirection supply-chain risk); unset it and rebuild" >&2
    exit 1
  fi
done
unset _v
# F-12: disable globbing and never word-split $PWD — a component with
# spaces/glob characters must stay one literal component. Validate
# every prefix component of $CARGO_TARGET_DIR through an O_NOFOLLOW
# descriptor walk BEFORE cargo runs (creating target/ through the
# validated parent dir_fd if absent), record each component's
# (dev, ino), and re-validate the same inodes by descriptor after
# the build: a symlink swap (O_NOFOLLOW open fails) or a different
# directory (inode mismatch) refuses deployment of the wasm.
set -f
if ! command -v python3 >/dev/null 2>&1; then
  echo "build-canister.sh: python3 is required (no unsafe fallback); refusing to build" >&2
  exit 1
fi
_VALIDATED_INODES="$(mktemp "${TMPDIR:-/tmp}/forge-build-inodes.XXXXXX")"
trap 'rm -f "$_VALIDATED_INODES"' EXIT
python3 - "$CARGO_TARGET_DIR" "$_VALIDATED_INODES" <<'PYEOF'
import os, sys
target, out = sys.argv[1], sys.argv[2]
# F-27: pin release subdirs too, not just the target prefix, so a
# swapped wasm32-unknown-unknown/release symlink/dir during build is
# caught by the post-build inode re-validation below.
parts = [p for p in os.path.abspath(target).split(os.sep) if p] + ["wasm32-unknown-unknown", "release"]
fd = os.open("/", os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
records = []
try:
    for i, p in enumerate(parts):
        try:
            os.mkdir(p, 0o755, dir_fd=fd)
        except FileExistsError:
            pass
        nfd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0), dir_fd=fd)
        st = os.fstat(nfd)
        records.append("%s %d %d" % (os.fsencode(p).hex(), st.st_dev, st.st_ino))
        os.close(fd)
        fd = nfd
finally:
    os.close(fd)
with open(out, "w") as f:
    f.write("\n".join(records) + "\n")
PYEOF
cargo build --locked --target wasm32-unknown-unknown --release -p forge-attestation-canister
python3 - "$CARGO_TARGET_DIR" "$_VALIDATED_INODES" <<'PYEOF'
import os, sys
target, expected_path = sys.argv[1], sys.argv[2]
want = []
for line in open(expected_path):
    if not line.strip():
        continue
    hx, d, i = line.split()
    want.append((os.fsdecode(bytes.fromhex(hx)), int(d), int(i)))
parts = [p for p in os.path.abspath(target).split(os.sep) if p] + ["wasm32-unknown-unknown", "release"]
fd = os.open("/", os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
seen = []
try:
    for p in parts:
        nfd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0), dir_fd=fd)
        st = os.fstat(nfd)
        seen.append((p, st.st_dev, st.st_ino))
        os.close(fd)
        fd = nfd
finally:
    os.close(fd)
if seen != want:
    sys.exit("build-canister.sh: target prefix inode changed during build (possible symlink swap); refusing to deploy")
PYEOF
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
import hashlib, os, secrets, stat, sys
target, dest = sys.argv[1], sys.argv[2]
def open_no_follow(parts, flags):
    fd = os.open("/", os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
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
