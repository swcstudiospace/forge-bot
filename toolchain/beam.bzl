# Origin: wanda
"""Erlang/OTP and Elixir at pinned versions, so that a test does not use the host's."""

_OTP_VERSION = "29.1.3"
_OTP_SHA256 = "1436e790ad4d3d0e8737c3f81010df48460be8bb981b24395ffdb50eb2bdf322"
_ELIXIR_VERSION = "1.20.5"
_ELIXIR_SHA256 = "f424d6f0bb710a1d4898f2645d8ad6cab3f5eab8d71848c0dda2579d3a8e8a06"

# The OTP build is not relocatable: its Install script writes this repository's absolute path into
# otp/bin/erl. It also runs against the host's glibc, libcrypto and /usr/bin. Actions and tests that
# use it therefore work only on a machine that has this repository at the same path: a local or
# single-image CI pool, not remote execution or a cache shared between differing hosts.

_BUILD = """# Origin: wanda
filegroup(
    name = "files",
    srcs = glob(
        ["otp/**", "elixir/**"],
        exclude = ["otp/lib/*/doc/**", "otp/lib/*/examples/**", "otp/lib/*/emacs/**"],
    ),
    visibility = ["//visibility:public"],
)

exports_files([
    "otp/bin/erl",
    "elixir/bin/elixir",
    "drift/wanda.MODULE.bazel",
    "drift/rattle.MODULE.bazel",
])
"""

def _impl(rctx):
    if rctx.os.name != "linux" or rctx.os.arch not in ["amd64", "x86_64"]:
        fail("The BEAM toolchain is pinned for x86-64 Linux, not %s %s" % (rctx.os.name, rctx.os.arch))

    # The OTP build is the Ubuntu 24.04 one: it needs that glibc or newer, and libcrypto 3.
    rctx.download_and_extract(
        url = "https://builds.hex.pm/builds/otp/ubuntu-24.04/OTP-%s.tar.gz" % _OTP_VERSION,
        sha256 = _OTP_SHA256,
        strip_prefix = "OTP-%s" % _OTP_VERSION,
        output = "otp",
    )
    rctx.download_and_extract(
        url = "https://builds.hex.pm/builds/elixir/v%s-otp-%s.zip" % (_ELIXIR_VERSION, _OTP_VERSION.split(".")[0]),
        sha256 = _ELIXIR_SHA256,
        output = "elixir",
    )
    result = rctx.execute(["./Install", "-minimal", str(rctx.path("otp"))], working_directory = "otp")
    if result.return_code != 0:
        fail("OTP's Install script failed: " + result.stderr)

    # For //toolchain:rust_drift_test. Neither file is exported by its own package, and a repository
    # rule can read both anyway. Reading them also re-runs this rule when either changes.
    rctx.file("drift/wanda.MODULE.bazel", rctx.read(Label("//:MODULE.bazel")), executable = False)
    rctx.file("drift/rattle.MODULE.bazel", rctx.read(Label("@rattle//:MODULE.bazel")), executable = False)
    rctx.file("BUILD.bazel", _BUILD, executable = False)

beam_toolchain = repository_rule(implementation = _impl)
