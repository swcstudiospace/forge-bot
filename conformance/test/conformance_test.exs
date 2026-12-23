# Origin: forge
defmodule Forge.ConformanceTest do
  use ExUnit.Case, async: true

  alias Forge.Conformance

  # The smallest core that satisfies transcripts/echo.jsonl. It tests the harness, not Forge.
  defmodule Echo do
    @behaviour Forge.Conformance.Core

    @impl true
    def new, do: :idle

    @impl true
    def step(state, %{"type" => "input", "content" => content}),
      do: {state, [%{"type" => "event.emit", "content" => content}]}

    def step(state, %{"type" => "cancel"}),
      do: {state, [%{"type" => "turn.end", "reason" => "interrupted"}]}
  end

  @echo "conformance/transcripts/echo.jsonl"

  test "a core that answers as recorded passes" do
    assert {:ok, steps} = Conformance.load(@echo)
    assert Conformance.run(steps, Echo) == :ok
  end

  test "the first differing answer is reported with its line" do
    {:ok, [first, second]} = Conformance.load(@echo)
    wrong = %{second | effects: [%{"type" => "turn.end", "reason" => "goal_completed"}]}

    assert {:error, %{line: 2, expected: expected, actual: actual}} =
             Conformance.run([first, wrong], Echo)

    assert expected == wrong.effects
    assert actual == second.effects
  end

  for {name, text} <- [
        empty: "\n",
        not_json: "{",
        extra_key: ~s({"event": {"type": "a"}, "effects": [], "note": 1}),
        untyped_event: ~s({"event": {}, "effects": []}),
        untyped_effect: ~s({"event": {"type": "a"}, "effects": [{}]}),
        effects_not_a_list: ~s({"event": {"type": "a"}, "effects": {}})
      ] do
    @tag :tmp_dir
    test "a transcript that is #{name} is refused", %{tmp_dir: dir} do
      path = Path.join(dir, "bad.jsonl")
      File.write!(path, unquote(text))
      assert {:error, message} = Conformance.load(path)
      assert message =~ "bad.jsonl"
    end
  end

  test "a missing transcript is refused" do
    assert {:error, _} = Conformance.load("conformance/transcripts/none.jsonl")
  end
end
