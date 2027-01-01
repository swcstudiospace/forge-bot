# Origin: wanda
"""An ExUnit test on the pinned toolchain, over Elixir sources compiled once by the build."""

ElixirEbinInfo = provider(
    doc = "The compiled modules of a target's Elixir sources, for tests and analysis gates.",
    fields = {"ebin": "Directory of .beam files, with debug info."},
)

# Not `elixirc --warnings-as-errors`: Elixir 1.20.5 accepts that flag and ignores it.
_COMPILE = """
[out | files] = System.argv()

case Kernel.ParallelCompiler.compile_to_path(files, out, return_diagnostics: true) do
  {:ok, _, %{compile_warnings: [], runtime_warnings: []}} -> :ok
  _ -> exit({:shutdown, 1})
end
"""

TOOLCHAIN_ATTRS = {
    "_elixir": attr.label(default = "@beam//:elixir/bin/elixir", allow_single_file = True),
    "_erl": attr.label(default = "@beam//:otp/bin/erl", allow_single_file = True),
    "_toolchain": attr.label(default = "@beam//:files"),
}

def _compile(ctx, name, srcs, deps):
    ebin = ctx.actions.declare_directory(name + ".ebin")
    args = ctx.actions.args()
    args.add(ctx.file._erl)
    args.add(ctx.file._elixir)
    for dep in deps:
        args.add_all("-pa", [dep], expand_directories = False)
    args.add("-e", _COMPILE)
    args.add("--")
    args.add_all([ebin], expand_directories = False)
    args.add_all(srcs)
    ctx.actions.run_shell(
        command = 'export PATH="$PWD/${1%/*}:$PWD/${2%/*}:/usr/bin:/bin" HOME="$PWD" LANG=C.UTF-8; shift 2; exec elixir "$@"',
        arguments = [args],
        inputs = depset(srcs + deps, transitive = [ctx.attr._toolchain[DefaultInfo].files]),
        outputs = [ebin],
        mnemonic = "Elixirc",
        progress_message = "Compiling Elixir sources of %{label}",
    )
    return ebin

def _library_impl(ctx):
    deps = [d[ElixirEbinInfo].ebin for d in ctx.attr.deps]
    return [
        DefaultInfo(files = depset(ctx.files.srcs)),
        ElixirEbinInfo(ebin = _compile(ctx, ctx.label.name, ctx.files.srcs, deps)),
    ]

def _aspect_impl(target, ctx):
    if ElixirEbinInfo in target:  # an elixir_library compiled its sources itself
        return []
    srcs = [f for f in target[DefaultInfo].files.to_list() if f.extension == "ex"]
    if not srcs:
        return []
    ebin = _compile(ctx, ctx.label.name, srcs, [])
    return [ElixirEbinInfo(ebin = ebin), OutputGroupInfo(elixir_ebin = depset([ebin]))]

# An aspect, so that every test and gate that names a filegroup shares one compile of it.
elixir_ebin_aspect = aspect(
    implementation = _aspect_impl,
    attrs = TOOLCHAIN_ATTRS,
)

elixir_library = rule(
    doc = "Elixir sources that call other sources: compiled against `deps`. Its files are the sources.",
    implementation = _library_impl,
    attrs = TOOLCHAIN_ATTRS | {
        "deps": attr.label_list(aspects = [elixir_ebin_aspect]),
        "srcs": attr.label_list(allow_files = [".ex"], allow_empty = False, mandatory = True),
    },
)

def shell_quote(text):
    return "'" + text.replace("'", "'\\''") + "'"

def _impl(ctx):
    ebins = [t[ElixirEbinInfo].ebin for t in ctx.attr.srcs if ElixirEbinInfo in t]

    # Bazel applies no aspect to a source file named directly, so those are compiled here.
    loose = [f for t in ctx.attr.srcs if ElixirEbinInfo not in t for f in t[DefaultInfo].files.to_list()]
    if loose:
        ebins.append(_compile(ctx, ctx.label.name, loose, ebins))

    words = [ctx.file._runner, ctx.file._erl, ctx.file._elixir] + ebins
    words = [shell_quote(f.short_path) for f in words] + ["--"] + [shell_quote(f.short_path) for f in ctx.files.tests]
    script = ctx.actions.declare_file(ctx.label.name + ".sh")
    ctx.actions.write(script, "#!/bin/sh\nexec bash %s\n" % " ".join(words), is_executable = True)
    files = [ctx.file._runner, ctx.file._erl, ctx.file._elixir] + ebins + ctx.files.tests + ctx.files.data
    return [DefaultInfo(
        executable = script,
        runfiles = ctx.runfiles(files = files, transitive_files = ctx.attr._toolchain[DefaultInfo].files),
    )]

elixir_test = rule(
    doc = "Runs the ExUnit files in `tests` against `srcs`. A compiler warning in either fails, " +
          "and so does a run in which no test executes.",
    implementation = _impl,
    test = True,
    attrs = TOOLCHAIN_ATTRS | {
        "data": attr.label_list(allow_files = True),
        "srcs": attr.label_list(allow_files = [".ex"], aspects = [elixir_ebin_aspect]),
        "tests": attr.label_list(allow_files = [".exs"], allow_empty = False, mandatory = True),
        "_runner": attr.label(default = "//toolchain:elixir_test.sh", allow_single_file = True),
    },
)
