# Origin: wanda
"""The go command of the build's Go SDK, for a test that has to run it."""

_TOOLCHAIN = "@rules_go//go:toolchain"

def _go_command_impl(ctx):
    sdk = ctx.toolchains[_TOOLCHAIN].sdk
    return [DefaultInfo(
        files = depset([sdk.go]),
        runfiles = ctx.runfiles(
            files = [sdk.go, sdk.root_file],
            transitive_files = depset(transitive = [sdk.headers, sdk.libs, sdk.srcs, sdk.tools]),
        ),
    )]

go_command = rule(
    implementation = _go_command_impl,
    toolchains = [_TOOLCHAIN],
)
