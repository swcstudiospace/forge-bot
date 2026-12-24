# Origin: wanda
"""One x86-64 Linux release binary, fetched by URL and sha256."""

def _impl(rctx):
    if rctx.os.name != "linux" or rctx.os.arch not in ["amd64", "x86_64"]:
        fail("The lint tools are pinned for x86-64 Linux, not %s %s" % (rctx.os.name, rctx.os.arch))
    if ".tar." in rctx.attr.url:
        rctx.download_and_extract(url = rctx.attr.url, sha256 = rctx.attr.sha256, strip_prefix = rctx.attr.strip_prefix)
    else:
        rctx.download(url = rctx.attr.url, sha256 = rctx.attr.sha256, output = rctx.attr.binary, executable = True)
    rctx.file("BUILD.bazel", "# Origin: wanda\nexports_files([%r])\n" % rctx.attr.binary, executable = False)

pinned_tool = repository_rule(
    implementation = _impl,
    attrs = {
        "binary": attr.string(mandatory = True, doc = "The executable's path once fetched."),
        "sha256": attr.string(mandatory = True),
        "strip_prefix": attr.string(),
        "url": attr.string(mandatory = True),
    },
)
