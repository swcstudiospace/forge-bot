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
parts = os.path.abspath(target).split(os.sep) + ["wasm32-unknown-unknown", "release"]
dir_fd = open_no_follow(parts, os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_DIRECTORY", 0))
try:
    src_fd = os.open("forge_attestation_canister.wasm", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
finally:
    os.close(dir_fd)
try:
    if not stat.S_ISREG(os.fstat(src_fd).st_mode):
        sys.exit("build-canister.sh: wasm artifact is not a regular file; refusing")
    tmp = dest + ".tmp.%d" % os.getpid()
    h = hashlib.sha256()
    with os.fdopen(src_fd, "rb") as src, os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644), "wb") as out:
        src_fd = None
        while True:
            b = src.read(65536)
            if not b:
                break
            h.update(b)
            out.write(b)
        out.flush()
        os.fsync(out.fileno())
    os.replace(tmp, dest)
    print(h.hexdigest() + "  " + dest)
finally:
    if src_fd is not None:
        os.close(src_fd)
PYEOF
else
  # F-35: never a fixed tmp name cp would follow through a pre-planted
  # symlink. Pid-suffixed tmp, created with noclobber (O_EXCL-like: an
  # existing path or symlink fails the create), re-checked for symlink
  # before and after the copy, then atomically renamed over dest.
  TMP="./forge-attestation.wasm.tmp.$$"
  if [ -e "$TMP" ] || [ -L "$TMP" ]; then
    echo "build-canister.sh: tmp path $TMP already exists; refusing" >&2
    exit 1
  fi
  ( set -o noclobber; : > "$TMP" ) 2>/dev/null || {
    echo "build-canister.sh: cannot create tmp $TMP exclusively; refusing" >&2
    exit 1
  }
  PRE_DIGEST="$(sha256sum -- "$WASM_SRC" | awk '{print $1}')"
  if [ -L "$TMP" ]; then
    echo "build-canister.sh: tmp $TMP became a symlink; refusing" >&2
    rm -f -- "$TMP"
    exit 1
  fi
  # F-49: copy through the FD opened at exclusive-create time inside
  # the same noclobber subshell — if the pathname is swapped for a
  # symlink afterwards, cat still writes to the created inode, never
  # through the symlink to an arbitrary target file.
  ( exec 3<>"$TMP"; cat -- "$WASM_SRC" >&3 ) || {
    echo "build-canister.sh: cannot copy wasm to tmp $TMP; refusing" >&2
    rm -f -- "$TMP"
    exit 1
  }
  POST_DIGEST="$(sha256sum -- "$WASM_SRC" | awk '{print $1}')"
  DEST_DIGEST="$(sha256sum -- "$TMP" | awk '{print $1}')"
  if [ -L "$WASM_SRC" ] || [ -L "$TMP" ] || [ "$PRE_DIGEST" != "$POST_DIGEST" ] || [ "$PRE_DIGEST" != "$DEST_DIGEST" ]; then
    echo "build-canister.sh: wasm artifact changed or became a symlink during copy; refusing" >&2
    rm -f -- "$TMP"
    exit 1
  fi
  mv -- "$TMP" ./forge-attestation.wasm
  sha256sum ./forge-attestation.wasm
fi
ls -la ./forge-attestation.wasm
