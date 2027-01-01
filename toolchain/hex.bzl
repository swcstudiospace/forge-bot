# Origin: wanda
"""One Hex package's sources, fetched from repo.hex.pm by version and sha256."""

_BUILD = """# Origin: wanda
filegroup(
    name = "files",
    srcs = glob(["**"]),
    visibility = ["//visibility:public"],
)
"""

def _impl(rctx):
    # The outer tarball, whose sha256 Hex publishes as the release's checksum, holds the sources in
    # a second one.
    rctx.download_and_extract(
        url = "https://repo.hex.pm/tarballs/%s-%s.tar" % (rctx.attr.package, rctx.attr.version),
        sha256 = rctx.attr.sha256,
        type = "tar",
    )
    rctx.extract("contents.tar.gz")
    rctx.delete("contents.tar.gz")
    rctx.file("BUILD.bazel", _BUILD, executable = False)

hex_package = repository_rule(
    implementation = _impl,
    attrs = {
        "package": attr.string(mandatory = True),
        "sha256": attr.string(mandatory = True),
        "version": attr.string(mandatory = True),
    },
)
