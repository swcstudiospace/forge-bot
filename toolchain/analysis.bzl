# Origin: wanda
"""Static analysis gates for the Elixir sources: Credo over the code, Dialyzer over the beams."""

load("//toolchain:elixir_test.bzl", "ElixirEbinInfo", "TOOLCHAIN_ATTRS", "elixir_ebin_aspect", "shell_quote")

# Hex packages are Mix projects, built here without `mix compile`: each is compiled from its own
# root, where Credo reads its templates, and Credo also reads its own project from Mix at compile
# time. Warnings in third-party code do not fail the build.
_COMPILE_PACKAGES = """
[out | projects] = System.argv()
out = Path.expand(out)
Mix.start()

for project <- Enum.map(projects, &Path.expand/1) do
  File.cd!(Path.dirname(project), fn ->
    Code.compile_file(project)
    sources = Path.wildcard("lib/**/*.ex")
    {:ok, _, _} = Kernel.ParallelCompiler.compile_to_path(sources, out, return_diagnostics: true)
    Mix.Project.pop()
  end)
end
"""

def _credo_ebin_impl(ctx):
    ebin = ctx.actions.declare_directory(ctx.label.name)
    files = [f for t in ctx.attr.packages for f in t[DefaultInfo].files.to_list()]
    args = ctx.actions.args()
    args.add(ctx.file._erl)
    args.add(ctx.file._elixir)
    args.add("-e", _COMPILE_PACKAGES)
    args.add("--")
    args.add_all([ebin], expand_directories = False)
    args.add_all([f for f in files if f.basename == "mix.exs"])
    ctx.actions.run_shell(
        command = 'export PATH="$PWD/${1%/*}:$PWD/${2%/*}:/usr/bin:/bin" HOME="$PWD" LANG=C.UTF-8; shift 2; exec elixir "$@"',
        arguments = [args],
        inputs = depset(files, transitive = [ctx.attr._toolchain[DefaultInfo].files]),
        outputs = [ebin],
        mnemonic = "CredoCompile",
        progress_message = "Compiling Credo for %{label}",
    )
    return [DefaultInfo(files = depset([ebin]))]

credo_ebin = rule(
    doc = "Compiles Credo and its dependencies. `packages` lists their sources, dependencies first.",
    implementation = _credo_ebin_impl,
    attrs = TOOLCHAIN_ATTRS | {
        "packages": attr.label_list(allow_empty = False, mandatory = True),
    },
)

def _test(ctx, inputs):
    words = [ctx.file._runner, ctx.file._erl, ctx.file._elixir] + inputs
    script = ctx.actions.declare_file(ctx.label.name + ".sh")
    command = " ".join([shell_quote(f.short_path) for f in words])
    ctx.actions.write(script, "#!/bin/sh\nexec bash %s\n" % command, is_executable = True)
    return [DefaultInfo(
        executable = script,
        runfiles = ctx.runfiles(files = words, transitive_files = ctx.attr._toolchain[DefaultInfo].files),
    )]

def _credo_test_impl(ctx):
    # Credo passes when it finds nothing to check.
    if not ctx.files.srcs:
        fail("credo_test has no Elixir sources")
    return _test(ctx, [ctx.file._credo, ctx.file._config] + ctx.files.srcs)

credo_test = rule(
    doc = "Runs `credo --strict` with /.credo.exs over exactly the files in `srcs`.",
    implementation = _credo_test_impl,
    test = True,
    attrs = TOOLCHAIN_ATTRS | {
        "srcs": attr.label_list(allow_files = [".ex"], allow_empty = False, mandatory = True),
        "_config": attr.label(default = "//:.credo.exs", allow_single_file = True),
        "_credo": attr.label(default = "//toolchain:credo_ebin", allow_single_file = True),
        "_runner": attr.label(default = "//toolchain:credo_test.sh", allow_single_file = True),
    },
)

def _dialyzer_test_impl(ctx):
    return _test(ctx, [t[ElixirEbinInfo].ebin for t in ctx.attr.srcs])

dialyzer_test = rule(
    doc = "Builds a PLT of OTP and Elixir, then runs Dialyzer over the compiled modules of `srcs`.",
    implementation = _dialyzer_test_impl,
    test = True,
    attrs = TOOLCHAIN_ATTRS | {
        "srcs": attr.label_list(allow_empty = False, mandatory = True, aspects = [elixir_ebin_aspect]),
        "_runner": attr.label(default = "//toolchain:dialyzer_test.sh", allow_single_file = True),
    },
)
