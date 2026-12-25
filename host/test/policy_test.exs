# Origin: wanda
defmodule Wanda.PolicyTest.Source do
  @moduledoc false
  @behaviour Wanda.Policy

  @impl true
  def rules(:raises), do: raise("no policy today")
  def rules(:exits), do: exit(:gone)
  def rules(:hangs), do: Process.sleep(:infinity)
  def rules(answer), do: answer
end

defmodule Wanda.PolicyTest.Answer do
  @moduledoc false
  @behaviour Wanda.Questioner

  @impl true
  def ask(question, {test, answer}) do
    send(test, {:asked, question})
    answer
  end
end

defmodule Wanda.PolicyTest do
  @moduledoc """
  The operator's rules as the host reads them, and what `clarify` takes and gives (SPEC sections
  6.2 and 7). What the core does with a decision is shown by its transcripts. Also how the host
  asks for an edit check, against a shell script that stands in for the core.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Wanda.{Clarify, EditCheck, Envelope, Policy}
  alias Wanda.Policy.JsonFile
  alias Wanda.PolicyTest.{Answer, Source}

  @moduletag :capture_log

  @tools [
    %{"name" => "read", "class" => "read", "decision" => "allow"},
    %{"name" => "shell", "class" => "execute", "decision" => "ask"},
    %{"name" => "send", "class" => "external"}
  ]

  defp decisions(source), do: Enum.map(Policy.apply_to(@tools, source), & &1["decision"])

  test "a rule replaces the decision of the tool that it names" do
    assert decisions(nil) == ["allow", "ask", nil]

    rules = %{"shell" => "allow", "send" => "ask", "nothing" => "deny"}
    assert decisions({Source, {:ok, rules}}) == ["allow", "allow", "ask"]
  end

  test "rules that cannot be read deny every tool" do
    for source <- [
          {:error, :not_there},
          :raises,
          :exits,
          {:ok, %{"shell" => "yes"}},
          {:ok, %{shell: "allow"}},
          {:ok, []},
          nil
        ] do
      assert decisions({Source, source}) == ["deny", "deny", "deny"], inspect(source)
    end

    assert decisions({Wanda.PolicyTest.NoSuchSource, nil}) == ["deny", "deny", "deny"]
  end

  test "a source that does not answer in time denies every tool" do
    assert Policy.read({Source, :hangs}) == {:error, :no_answer}
    assert decisions({Source, :hangs}) == ["deny", "deny", "deny"]
  end

  test "a problem with the rules is logged once, and again when it comes back" do
    slip = {Source, {:ok, %{"no_such_tool" => "deny"}}}
    assert capture_log(fn -> decisions(slip) end) =~ "no_such_tool"
    refute capture_log(fn -> decisions(slip) end) =~ "no_such_tool"

    broken = {Source, {:error, :not_there}}
    assert capture_log(fn -> decisions(broken) end) =~ "cannot be read"
    refute capture_log(fn -> decisions(broken) end) =~ "cannot be read"

    # The same source reads well again, then fails again.
    path = tmp("comes-and-goes.json")
    on_exit(fn -> File.rm(path) end)
    assert capture_log(fn -> decisions({JsonFile, path}) end) =~ "cannot be read"
    File.write!(path, ~s({"tools": {}}))
    decisions({JsonFile, path})
    File.rm!(path)
    assert capture_log(fn -> decisions({JsonFile, path}) end) =~ "cannot be read"
  end

  defp tmp(name) do
    dir = System.get_env("TEST_TMPDIR", System.tmp_dir!())
    Path.join(dir, "#{System.unique_integer([:positive])}-#{name}")
  end

  test "rules are read from a file of one shape, and nothing else" do
    path = tmp("policy.json")
    dir = Path.dirname(path)
    on_exit(fn -> File.rm(path) end)

    assert JsonFile.rules(path) == {:error, :enoent}

    File.write!(path, ~s({"tools": {"shell": "deny"}}))
    assert decisions({JsonFile, path}) == ["allow", "deny", nil]

    for text <- [
          "",
          "{",
          "[]",
          ~s({"tool": {}}),
          ~s({"tools": {}, "more": 1}),
          ~s({"tools": {}} {}),
          ~s({"tools": {"shell": "allow", "shell": "deny"}}),
          ~s({"tools": {}, "tools": {}})
        ] do
      File.write!(path, text)
      assert decisions({JsonFile, path}) == ["deny", "deny", "deny"], text
    end

    File.write!(path, "")
    assert JsonFile.rules(path) == {:error, :malformed}

    File.write!(path, ~s({"tools": {}}) <> String.duplicate(" ", 70_000))
    assert JsonFile.rules(path) == {:error, :too_large}
    assert {:error, _} = JsonFile.rules(dir)
    # A file whose size reads as 0 and that holds far more than the cap.
    assert JsonFile.rules("/proc/kallsyms") == {:error, :too_large}
    assert JsonFile.rules("policy.json") == {:error, :relative_path}
  end

  defp clarify(args, answer),
    do: Clarify.run(%{id: "c1", args: args}, "s1", {Answer, {self(), answer}})

  test "a question reaches the operator with its options, and the answer comes back" do
    args = %{"question" => "Which?", "options" => ["a", "b"]}
    assert clarify(args, {:ok, "a"}) == {:ok, %{"answer" => "a"}}

    assert_received {:asked, %{id: "c1", session: "s1", question: "Which?", options: ["a", "b"]}}

    assert clarify(%{"question" => "Which?"}, {:error, "busy"}) == {:error, "busy"}
    assert clarify(%{"question" => "Which?"}, :shrug) == {:error, "there was no answer"}

    assert clarify(%{"question" => "Which?"}, {:ok, <<255>>}) ==
             {:error, "the answer cannot be kept"}
  end

  test "an empty answer is called empty" do
    assert clarify(%{"question" => "Which?"}, {:ok, ""}) ==
             {:error, "the operator gave an empty answer"}
  end

  test "a question of another shape is not asked" do
    for args <- [
          %{},
          %{"question" => ""},
          %{"question" => 1},
          %{"question" => String.duplicate("q", 4_097)},
          %{"question" => "q", "options" => "a"},
          %{"question" => "q", "options" => List.duplicate("a", 11)},
          %{"question" => "q", "options" => [""]}
        ] do
      assert {:error, "give a question" <> _} = clarify(args, {:ok, "never"})
    end

    refute_received {:asked, _}
  end

  # A core that reads the start of the question and then does as `then_do` says.
  defp core(then_do, args \\ []),
    do: {"/bin/sh", ["-c", "/usr/bin/head -c 4 >/dev/null; " <> then_do, "core" | args]}

  defp answering(payload) do
    path = tmp("answer")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, <<byte_size(payload)::32, payload::binary>>)
    core(~s(/bin/cat "$1"; exec /bin/cat >/dev/null), [path])
  end

  defp frame(type, body) do
    {:ok, frame} = Envelope.encode(%{seq: 0, type: type, run_id: "edit", body: body})
    frame
  end

  defp edit_check(core), do: EditCheck.check(core, 3, [{0, 3}], [{0, 1}])

  test "an answer that is no verdict is an error, never a yes" do
    for type <- ["error", "echo.reply", "edit.refused"] do
      assert edit_check(answering(frame(type, %{}))) == {:error, :unexpected_answer}, type
    end

    assert edit_check(answering("not json")) == {:error, :invalid_json}
    assert edit_check(core("exit 3")) == {:error, {:exit, 3}}
  end

  # A core that notes that it started, under the caller's number, and never answers.
  defp silent(log, caller),
    do: {"/bin/sh", ["-c", ~s(echo "$2" >>"$1"; exec /bin/cat >/dev/null), "core", log, caller]}

  defp started(log, count) do
    lines =
      case File.read(log) do
        {:ok, text} -> String.split(text)
        {:error, :enoent} -> []
      end

    if length(lines) >= count do
      lines
    else
      Process.sleep(10)
      started(log, count)
    end
  end

  test "only so many cores run at once, and a caller that dies gives up its place" do
    log = tmp("started")
    on_exit(fn -> File.rm(log) end)
    most = EditCheck.max_running()

    callers =
      Map.new(1..(most + 3), fn n ->
        caller = Integer.to_string(n)
        {caller, spawn(fn -> edit_check(silent(log, caller)) end)}
      end)

    on_exit(fn -> Enum.each(Map.values(callers), &Process.exit(&1, :kill)) end)

    first = started(log, most)
    # Long enough for one more core to start, if nothing held it back.
    Process.sleep(300)
    assert length(started(log, most)) == most

    Enum.each(first, &Process.exit(callers[&1], :kill))
    assert length(started(log, most + 3)) == most + 3
  end
end
