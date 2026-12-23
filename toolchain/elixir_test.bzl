# Origin: forge
"""An ExUnit test on the pinned toolchain."""

def _quote(text):
    return "'" + text.replace("'", "'\\''") + "'"

def _impl(ctx):
    words = [ctx.file._runner, ctx.file._erl, ctx.file._elixir] + ctx.files.srcs
    words = [_quote(f.short_path) for f in words] + ["--"] + [_quote(f.short_path) for f in ctx.files.tests]
    script = ctx.actions.declare_file(ctx.label.name + ".sh")
    ctx.actions.write(script, "#!/bin/sh\nexec bash %s\n" % " ".join(words), is_executable = True)
    files = [ctx.file._runner, ctx.file._erl, ctx.file._elixir] + ctx.files.srcs + ctx.files.tests + ctx.files.data
    return [DefaultInfo(
        executable = script,
        runfiles = ctx.runfiles(files = files, transitive_files = ctx.attr._toolchain[DefaultInfo].files),
    )]

elixir_test = rule(
    doc = "Compiles `srcs` with warnings as errors, then runs the ExUnit files in `tests`.",
    implementation = _impl,
    test = True,
    attrs = {
        "data": attr.label_list(allow_files = True),
        "srcs": attr.label_list(allow_files = [".ex"]),
        "tests": attr.label_list(allow_files = [".exs"], allow_empty = False, mandatory = True),
        "_elixir": attr.label(default = "@beam//:elixir/bin/elixir", allow_single_file = True),
        "_erl": attr.label(default = "@beam//:otp/bin/erl", allow_single_file = True),
        "_runner": attr.label(default = "//toolchain:elixir_test.sh", allow_single_file = True),
        "_toolchain": attr.label(default = "@beam//:files"),
    },
)
