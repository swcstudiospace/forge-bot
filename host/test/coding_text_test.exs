# Origin: wanda
defmodule Wanda.CodingTextTest do
  @moduledoc "What a model was shown, and a file as lines."
  use ExUnit.Case, async: true

  alias Wanda.Executor.Guest.{Shown, Text}

  defp tool(name, content, status \\ "ok"),
    do: %{"role" => "tool", "name" => name, "status" => status, "content" => content}

  defp reply, do: %{"role" => "assistant", "text" => "", "calls" => []}

  defp lines(path, tag, shown),
    do: %{"path" => path, "tag" => tag, "hash" => tag <> "full", "shown" => shown}

  test "only results from before the reply that asks count, one version at a time" do
    context = [
      reply(),
      tool("read", lines("a", "t1", [[1, 3]])),
      tool("search", %{
        "files" => [lines("a", "t1", [[4, 4], [9, 9]]), lines("b", "t1", [[1, 1]])]
      }),
      tool("read", lines("a", "t2", [[1, 1]])),
      tool("read", lines("a", "t1", [[20, 20]]), "failed"),
      tool("shell", lines("a", "t1", [[30, 30]])),
      reply(),
      tool("read", lines("a", "t1", [[50, 50]]))
    ]

    assert Shown.versions(context, "./x/../a") == %{
             "t1" => %{hash: "t1full", ranges: [{1, 4}, {9, 9}]},
             "t2" => %{hash: "t2full", ranges: [{1, 1}]}
           }

    assert Shown.versions(context, "c") == %{}
    assert Shown.normalize("~/a/./b/../c") == "~/a/c"
    assert Shown.normalize("../a/..//") == ".."
    assert Shown.normalize("./") == "."
    assert Shown.versions([], "a") == %{}
  end

  test "a job is read from where the last look at it ended" do
    state = fn job, out, err -> %{"job" => job, "stdout_next" => out, "stderr_next" => err} end

    context = [
      tool("job_poll", state.("j", 3, 0)),
      tool("job_wait", state.("k", 100, 100)),
      tool("job_wait", state.("j", 9, 2)),
      tool("job_start", %{"job" => "j"}),
      tool("job_wait", %{"job" => "j", "state" => "running"})
    ]

    assert Shown.offsets(context, "j") == %{stdout: 9, stderr: 2}
    assert Shown.offsets(context, "none") == %{stdout: 0, stderr: 0}
  end

  test "offsets are bounded by the reply that makes the call" do
    poll = fn id, out, err ->
      %{
        "role" => "tool",
        "id" => id,
        "name" => "job_poll",
        "content" => %{"job" => "j", "stdout_next" => out, "stderr_next" => err}
      }
    end

    calls =
      for id <- ["c1", "c2", "c3"],
        do: %{"id" => id, "name" => "job_poll", "args" => %{"job" => "j"}}

    reply = %{"role" => "assistant", "text" => "", "calls" => calls}
    prior = poll.("c0", 3, 1)
    first = poll.("c1", 9, 2)
    later = poll.("c3", 99, 99)

    # A later call of the same reply does not move where the first call starts.
    assert Shown.offsets([prior, reply, later], "j", "c1") == %{stdout: 3, stderr: 1}
    # Nor where a repeat starts: the first has not answered yet.
    assert Shown.offsets([prior, reply, later], "j", "c2") ==
             %{stdout: 3, stderr: 1, repeat: true}

    # Once the first has answered, the second goes on from where it ended.
    assert Shown.offsets([prior, reply, first, later], "j", "c2") == %{stdout: 9, stderr: 2}

    # In the next reply the repeat's answer, which gives no offsets, moves nothing.
    left =
      %{"role" => "tool", "id" => "c2", "name" => "job_poll", "content" => %{"job" => "j"}}

    next = %{
      "role" => "assistant",
      "text" => "",
      "calls" => [%{"id" => "c4", "name" => "job_poll", "args" => %{"job" => "j"}}]
    }

    assert Shown.offsets([prior, reply, first, left, next], "j", "c4") == %{stdout: 9, stderr: 2}
  end

  test "a file is split into lines and put back as it was" do
    for data <- [
          "",
          "a",
          "a\n",
          "a\nb",
          "a\r\nb\r\n",
          "a\r\nb",
          "a\r\nb\n",
          "\n\n",
          <<0xEF, 0xBB, 0xBF, "a\n">>,
          "a\rb\n",
          "a\r\nb\r\r\nc\n",
          "a\r\nb\r"
        ] do
      assert Text.join(Text.split(data)) == data, inspect(data)
    end

    assert %{lines: [{"a", "\r\n"}, {"b\r", "\r\n"}, {"c", "\n"}]} =
             Text.split("a\r\nb\r\r\nc\n")

    assert %{bom: true, lines: [{"a", "\n"}]} = Text.split(<<0xEF, 0xBB, 0xBF, "a\n">>)
    assert Text.show("a\r") == {"a", false}
  end

  test "a splice gives new lines the ends of their place and leaves the others alone" do
    splice = fn data, changes ->
      {text, placed} = Text.splice(Text.split(data), changes)
      {Text.join(text), placed}
    end

    assert splice.("a\r\nb\r\r\nc\n", [{0, 1, ["x\r", "y"]}]) ==
             {"x\r\ny\r\nb\r\r\nc\n", [{0, 2}]}

    assert splice.("a\r\nb\r\nc\n", [{2, 3, ["z"]}]) == {"a\r\nb\r\nz\n", [{2, 1}]}
    assert splice.("a\r\nb", [{2, 2, ["c"]}]) == {"a\r\nb\r\nc", [{2, 1}]}
    assert splice.("a\nb", [{1, 2, ["B", "C"]}]) == {"a\nB\nC", [{1, 2}]}
    assert splice.("a\nb", [{0, 0, ["z"]}]) == {"z\na\nb", [{0, 1}]}

    assert splice.("a\nb\n", [{0, 1, []}, {1, 1, ["x"]}, {2, 2, ["y"]}]) ==
             {"x\nb\ny\n", [{0, 0}, {0, 1}, {2, 1}]}

    assert splice.("", [{0, 0, ["a"]}]) == {"a\n", [{0, 1}]}
  end

  test "text is found when ends of lines or one indentation differ, and only once" do
    lines = ["def f do", "    a()  ", "", "    b()", "end", "  a()"]
    assert {:ok, 1, 3, fit} = Text.find(lines, "a()\n\nb()\n")
    assert fit.("c()") == {:ok, "    c()"}
    assert fit.("") == {:ok, ""}

    assert {:ok, 0, 1, same} = Text.find(["x = 1  "], "x = 1")
    assert same.("y") == {:ok, "y"}

    assert {:ok, 0, 2, less} = Text.find(["a", "  b"], "    a\n      b")
    assert less.("    c") == {:ok, "c"}
    assert less.("c") == :error

    assert Text.find(lines, "a()") == {:error, :ambiguous}
    assert Text.find(lines, "c()") == {:error, :not_found}
    assert Text.find(lines, "\n\n") == {:error, :not_found}
    # A long text is looked for without building a window of the file for each line.
    big = List.duplicate("x", 20_000)
    assert Text.find(big, String.duplicate("x\n", 900) <> "y") == {:error, :not_found}
    assert Text.find(big, "x\nx") == {:error, :ambiguous}
    # A search whose rarest line is still everywhere is refused, not run.
    assert Text.find(big, String.duplicate("x\n", 500)) == {:error, :too_costly}
    # One rare line among many common ones is enough to place a long text.
    held = List.duplicate("x", 30_000) ++ ["y"] ++ List.duplicate("x", 30_000)
    wanted = String.duplicate("x\n", 400) <> "y\n" <> String.duplicate("x\n", 400)
    assert {:ok, 29_600, 801, _fit} = Text.find(held, wanted)
    # The rare line may be indented by a shift that the rest shares.
    assert {:ok, 1, 2, _fit} = Text.find(["b", "  }", "  rare", "}"], "}\nrare")

    # The indentation has to be the same for every line.
    assert Text.find(["  a", "    b"], "a\nb") == {:error, :not_found}
  end
end
