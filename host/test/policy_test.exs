# Origin: forge
defmodule Forge.PolicyTest.Source do
  @moduledoc false
  @behaviour Forge.Policy

  @impl true
  def rules(:raises), do: raise("no policy today")
  def rules(:exits), do: exit(:gone)
  def rules(answer), do: answer
end

defmodule Forge.PolicyTest.Answer do
  @moduledoc false
  @behaviour Forge.Questioner

  @impl true
  def ask(question, {test, answer}) do
    send(test, {:asked, question})
    answer
  end
end

defmodule Forge.PolicyTest do
  @moduledoc """
  The operator's rules as the host reads them, and what `clarify` takes and gives (SPEC sections
  6.2 and 7). What the core does with a decision is shown by its transcripts.
  """
  use ExUnit.Case, async: true

  alias Forge.{Clarify, Policy}
  alias Forge.Policy.JsonFile
  alias Forge.PolicyTest.{Answer, Source}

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

    assert decisions({Forge.PolicyTest.NoSuchSource, nil}) == ["deny", "deny", "deny"]
  end

  test "rules are read from a file of one shape, and nothing else" do
    dir = System.get_env("TEST_TMPDIR", System.tmp_dir!())
    path = Path.join(dir, "policy-#{System.unique_integer([:positive])}.json")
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

    File.write!(path, ~s({"tools": {}}) <> String.duplicate(" ", 70_000))
    assert {:error, _} = JsonFile.rules(path)
    assert {:error, _} = JsonFile.rules(dir)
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
end
