# Origin: wanda
defmodule Wanda.CodingToolsTest do
  @moduledoc """
  The coding tools against a guest and the core that decides edits (roadmap, Phase 8), each called
  as a session calls it.
  """
  use ExUnit.Case, async: true

  alias Wanda.{Core, EditCheck, Guest}
  alias Wanda.Executor.Guest, as: Tools

  @moduletag timeout: 280_000
  @moduletag :capture_log

  setup do
    tree =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "coding-tools-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tree)
    on_exit(fn -> File.rm_rf!(tree) end)
    executor = Path.expand("guest/wanda-executor")
    guest = start_supervised!({Guest, executor: executor, root: tree})
    opts = [guest: guest, core: Core.command(Path.expand("core/main/wanda_core"))]
    %{tree: tree, opts: opts}
  end

  # Runs one call as a session does: the context is what came before the reply that asks for it.
  defp tool(context, name, args, messages \\ []) do
    call = %{id: "c#{System.unique_integer([:positive])}", name: name, args: args}
    reply = %{"role" => "assistant", "text" => "", "calls" => []}
    known = Enum.reverse(messages ++ [reply])
    call = Map.put(call, :context, Tools.context(call, known, context.opts))
    result = Tools.run(call, fn _output -> :ok end, context.opts)

    case result do
      {:ok, content} ->
        {:ok, content,
         messages ++
           [reply, %{"role" => "tool", "name" => name, "status" => "ok", "content" => content}]}

      {:error, why} ->
        {:error, why}
    end
  end

  defp put(context, path, data), do: File.write!(Path.join(context.tree, path), data)
  defp get(context, path), do: File.read!(Path.join(context.tree, path))

  defp seen(context, path, args \\ %{}) do
    {:ok, content, messages} = tool(context, "read", Map.put(args, "path", path))
    {content, messages}
  end

  test "a read gives numbered lines, a window of them and what it could not show", context do
    put(
      context,
      "a",
      <<0xEF, 0xBB, 0xBF, "one\r\ntwo\r\n", String.duplicate("x", 3_000)::binary, "\r\n">>
    )

    {content, _} = seen(context, "a")
    assert content["content"] =~ "1:one\n2:two\n3:xxx"
    assert content["content"] =~ "[line cut]\n"
    assert content["shown"] == [[1, 2]]
    assert %{"total_lines" => 3, "truncated" => false} = content

    {content, _} = seen(context, "a", %{"from" => 2, "limit" => 1})
    assert %{"content" => "2:two\n", "shown" => [[2, 2]], "truncated" => true} = content

    put(context, "empty", "")
    assert {%{"total_lines" => 0, "content" => "", "shown" => []}, _} = seen(context, "empty")

    put(context, "bin", <<0, 1, 2, 255>>)
    assert {:error, "the file is not text"} = tool(context, "read", %{"path" => "bin"})
    assert {:error, "outside_tree: " <> _} = tool(context, "read", %{"path" => "../a"})
    assert {:error, "not_found: " <> _} = tool(context, "read", %{"path" => "gone"})
    assert {:error, "from is" <> _} = tool(context, "read", %{"path" => "a", "from" => 0})
    assert {:error, "the arguments of read" <> _} = tool(context, "read", %{"path" => 3})
  end

  test "changes by line keep the file's line ends, byte order mark and last line", context do
    put(context, "a", <<0xEF, 0xBB, 0xBF, "one\r\ntwo\r\nthree">>)
    {content, messages} = seen(context, "a")

    edits = [
      %{"after" => 3, "lines" => ["four"]},
      %{"from" => 2, "to" => 2, "lines" => []},
      %{"after" => 0, "lines" => ["zero", ""]}
    ]

    args = %{"path" => "./a", "tag" => content["tag"], "edits" => edits}
    assert {:ok, result, _} = tool(context, "edit", args, messages)
    assert get(context, "a") == <<0xEF, 0xBB, 0xBF, "zero\r\n\r\none\r\nthree\r\nfour">>
    assert result["content"] == "1:zero\n2:\n3:one\n4:three\n5:four\n"

    put(context, "empty", "")
    {content, messages} = seen(context, "empty")
    edits = [%{"after" => 0, "lines" => ["a"]}]
    args = %{"path" => "empty", "tag" => content["tag"], "edits" => edits}
    assert {:ok, _, _} = tool(context, "edit", args, messages)
    assert get(context, "empty") == "a\n"
  end

  test "an edit that may not be applied changes nothing", context do
    data = "a\nb\nc\nd\n"
    put(context, "a", data)
    {content, messages} = seen(context, "a", %{"limit" => 2})
    tag = content["tag"]

    edit = fn edits, tag ->
      tool(context, "edit", %{"path" => "a", "tag" => tag, "edits" => edits}, messages)
    end

    line = fn from, to -> %{"from" => from, "to" => to, "lines" => ["x"]} end

    assert {:error, "line 3 was not shown" <> _} = edit.([line.(2, 3)], tag)
    assert {:error, "line 4 was not shown" <> _} = edit.([%{"after" => 4, "lines" => ["x"]}], tag)
    assert {:error, "the file has 4 lines"} = edit.([line.(5, 5)], tag)
    assert {:error, "two changes overlap at line 2"} = edit.([line.(2, 2), line.(1, 2)], tag)

    assert {:error, "you were not shown a version" <> _} =
             edit.([line.(1, 1)], "0000000000000000")

    assert {:error, "each change is" <> _} =
             edit.([%{"from" => 2, "to" => 1, "lines" => []}], tag)

    assert {:error, "each change is" <> _} = edit.([%{"after" => 1, "lines" => ["a\nb"]}], tag)
    assert {:error, "edits is a list" <> _} = edit.([], tag)

    # Nothing shown at all.
    assert {:error, "you were not shown" <> _} =
             tool(context, "edit", %{"path" => "a", "tag" => tag, "edits" => [line.(1, 1)]})

    # A core that cannot be asked allows nothing.
    broken = %{context | opts: Keyword.put(context.opts, :core, {"/bin/false", []})}

    assert {:error, "the edit could not be checked" <> _} =
             tool(
               broken,
               "edit",
               %{"path" => "a", "tag" => tag, "edits" => [line.(1, 1)]},
               messages
             )

    assert get(context, "a") == data

    put(context, "a", data <> "e\n")
    assert {:error, "the file has changed" <> _} = edit.([line.(1, 1)], tag)
    assert get(context, "a") == data <> "e\n"
  end

  test "text is replaced exactly or forgivingly, on lines that were shown", context do
    put(context, "a.py", "def f():\n    x = 1\n    return x\n\ny = 1\n")
    {_, messages} = seen(context, "a.py", %{"limit" => 3})

    replace = fn old, new, messages ->
      tool(context, "edit", %{"path" => "a.py", "old" => old, "new" => new}, messages)
    end

    assert {:error, "read the file before changing it"} = replace.("x = 1", "x = 2", [])
    assert {:error, "line 5 was not shown" <> _} = replace.("y = 1", "y = 2", messages)
    assert {:error, "old is in the file more than once"} = replace.(" = 1", " = 2", messages)
    assert {:error, "old is not in the file"} = replace.("z", "w", messages)

    assert {:ok, result, after_one} =
             replace.("x = 1\n    return x", "x = 2\n    return x", messages)

    assert result["content"] =~ "2:    x = 2\n"

    # Indented less than the file: the same shift is given to the new lines.
    assert {:ok, _, _} =
             replace.("x = 2  \nreturn x\n", "x = 3\nif x:\n    return x\n", after_one)

    assert get(context, "a.py") == "def f():\n    x = 3\n    if x:\n        return x\n\ny = 1\n"

    assert {:ok, %{"total_lines" => 1}, _} =
             tool(context, "edit", %{"path" => "new", "old" => "", "new" => "n\n"})

    assert {:error, "conflict: " <> _} =
             tool(context, "edit", %{"path" => "new", "old" => "", "new" => "n\n"})
  end

  test "text replacement touches no line that was not shown and keeps the line ends", context do
    put(context, "a", "one\ntwo\nthree\n")
    {_, messages} = seen(context, "a", %{"limit" => 1})

    replace = fn path, old, new, messages ->
      tool(context, "edit", %{"path" => path, "old" => old, "new" => new}, messages)
    end

    # Without the line end, the second line would be joined to the change.
    assert {:error, "line 2 was not shown" <> _} = replace.("a", "one\n", "ONE", messages)
    assert {:error, "line 2 was not shown" <> _} = replace.("a", "ne\n", "", messages)
    assert get(context, "a") == "one\ntwo\nthree\n"
    assert {:ok, _, messages} = replace.("a", "one\n", "ONE\n", messages)
    assert {:ok, _, _} = replace.("a", "ONE\n", "", messages)
    assert get(context, "a") == "two\nthree\n"

    put(context, "crlf", "foo();\r\nb\r\n")
    {_, messages} = seen(context, "crlf")
    assert {:ok, _, messages} = replace.("crlf", "foo();", "foo();\nbar();", messages)
    assert get(context, "crlf") == "foo();\r\nbar();\r\nb\r\n"
    assert {:ok, _, _} = replace.("crlf", "bar();\nb", "baz();\nc", messages)
    assert get(context, "crlf") == "foo();\r\nbaz();\r\nc\r\n"
  end

  test "a file with more runs of shown lines than one question holds is still edited", context do
    data = Enum.map_join(1..9_000, fn n -> "#{rem(n, 2)}\n" end)
    put(context, "a", data)

    {:ok, found, messages} =
      tool(context, "search", %{"pattern" => "1", "limit" => 1_000})

    [%{"tag" => tag, "shown" => shown}] = found["files"]
    assert length(shown) == 1_000
    edits = [%{"from" => 3, "to" => 3, "lines" => ["x"]}]

    assert {:ok, _, _} =
             tool(context, "edit", %{"path" => "a", "tag" => tag, "edits" => edits}, messages)

    ranges = for n <- 1..5_000, do: {2 * n, 2 * n + 1}
    assert EditCheck.check(context.opts[:core], 20_000, ranges, [{8_000, 8_001}]) == :ok
  end

  test "a path is only a path: a tilde is a name", context do
    assert {:ok, %{"path" => "~/n"}, _} =
             tool(context, "write", %{"path" => "~/n", "content" => "x\n"})

    assert get(context, "~/n") == "x\n"
  end

  test "a file is written only where it is new or was shown whole", context do
    write = fn path, content, messages ->
      tool(context, "write", %{"path" => path, "content" => content}, messages)
    end

    assert {:ok, %{"total_lines" => 2}, messages} = write.("d/a", "1\n2\n", [])
    # What was written is known.
    assert {:ok, _, _} = write.("d/a", "3\n", messages)
    assert {:error, "read the file before" <> _} = write.("d/a", "4\n", [])
    assert {:error, "the file has changed" <> _} = write.("d/a", "4\n", messages)
    {_, messages} = seen(context, "d/a")
    assert {:ok, _, _} = write.("d/a", "4\n", messages)
    assert get(context, "d/a") == "4\n"
    assert {:error, "not_a_file: " <> _} = write.("d", "x", [])
  end

  test "a search says what it shows, and a list what there is", context do
    put(context, "a", "x\nfind me\nx\n")
    File.mkdir_p!(Path.join(context.tree, "sub"))
    put(context, "sub/b", "FIND ME too\n")

    assert {:ok, found, messages} =
             tool(context, "search", %{"pattern" => "find me", "ignore_case" => true})

    assert [%{"path" => "a", "content" => "2:find me\n"}, %{"path" => "sub/b"}] = found["files"]
    assert %{"truncated" => false, "skipped" => 0} = found
    edits = [%{"from" => 2, "to" => 2, "lines" => ["found"]}]
    [%{"tag" => tag} | _] = found["files"]

    assert {:ok, _, _} =
             tool(context, "edit", %{"path" => "a", "tag" => tag, "edits" => edits}, messages)

    assert {:ok, %{"entries" => entries}, _} = tool(context, "list", %{})
    assert Enum.map(entries, & &1["name"]) == ["a", "sub"]
    assert {:error, "bad_request: " <> _} = tool(context, "search", %{"pattern" => "("})
    assert {:error, "limit is" <> _} = tool(context, "search", %{"pattern" => "a", "limit" => 0})
  end

  test "the core's verdict is what the host gets", context do
    core = context.opts[:core]
    assert EditCheck.check(core, 3, [{0, 3}], [{0, 1}]) == :ok
    assert EditCheck.check(core, 3, [{0, 1}], [{0, 2}]) == {:refused, {"unseen_lines", 0, 1}}
  end

  test "a job is the session's that started it", context do
    run = fn session, name, args ->
      Tools.run(
        %{id: "c", name: name, args: args, session: session},
        fn _ -> :ok end,
        context.opts
      )
    end

    assert {:ok, %{"job" => job}} = run.("a", "job_start", %{"command" => "sleep 100"})

    for name <- ["job_poll", "job_wait", "job_kill"] do
      assert {:error, "not_found: " <> _} = run.("b", name, %{"job" => job})
    end

    assert {:ok, %{"ended_it" => true}} = run.("a", "job_kill", %{"job" => job})
  end

  test "a job that runs out of time says so, and a long output comes in pieces", context do
    assert {:ok, %{"job" => job}, _} =
             tool(context, "job_start", %{"command" => "sleep 100", "timeout_ms" => 200})

    assert {:ok, ended, _} = tool(context, "job_wait", %{"job" => job, "timeout_ms" => 30_000})
    assert %{"state" => "exited", "timed_out" => true, "killed" => false} = ended

    assert {:ok, %{"job" => job}, _} =
             tool(context, "job_start", %{"command" => "printf a; printf 'é%.0s' $(seq 50000)"})

    assert {:ok, first, messages} =
             tool(context, "job_wait", %{"job" => job, "timeout_ms" => 30_000})

    assert {:ok, second, _} =
             tool(context, "job_wait", %{"job" => job, "timeout_ms" => 30_000}, messages)

    # A character that the end of a piece would cut comes whole in the next one.
    assert first["more"] and not second["more"]
    assert first["stdout"] <> second["stdout"] == "a" <> String.duplicate("é", 50_000)
    assert first["stdout_next"] + byte_size(second["stdout"]) == second["stdout_next"]
    assert {:error, "not_found: " <> _} = tool(context, "job_poll", %{"job" => "job-none"})
    assert {:error, "the arguments of job_kill" <> _} = tool(context, "job_kill", %{})
  end

  # Waits on a job, and gives the content with what was passed on as it came.
  defp watched(context, job, timeout, messages) do
    test = self()
    args = %{"job" => job, "timeout_ms" => timeout}
    call = %{id: "w#{System.unique_integer([:positive])}", name: "job_wait", args: args}
    reply = %{"role" => "assistant", "text" => "", "calls" => []}
    known = Enum.reverse(messages ++ [reply])
    call = Map.put(call, :context, Tools.context(call, known, context.opts))

    {:ok, content} =
      Tools.run(call, fn {name, data} -> send(test, {name, data}) end, context.opts)

    result = %{"role" => "tool", "name" => "job_wait", "status" => "ok", "content" => content}
    {content, messages ++ [reply, result]}
  end

  defp passed_on(seen \\ "") do
    receive do
      {"stdout", data} -> passed_on(seen <> data)
    after
      0 -> seen
    end
  end

  test "output that is passed on while a job runs is passed on once", context do
    command = "printf 'a\\342\\202'; while [ ! -e go ]; do sleep 0.05; done; printf '\\254b\\342'"
    assert {:ok, %{"job" => job}, _} = tool(context, "job_start", %{"command" => command})

    {first, messages} = watched(context, job, 1_000, [])
    assert first["state"] == "running"
    put(context, "go", "")
    {second, _messages} = watched(context, job, 30_000, messages)

    assert second["state"] == "exited"
    # The character that the first look cut is passed on whole, once. The half one that the job
    # ended on is passed on as it is.
    assert passed_on() == <<"a€b", 0xE2>>
    assert first["stdout"] <> second["stdout"] == "a€b\uFFFD"
  end
end
