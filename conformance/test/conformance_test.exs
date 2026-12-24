# Origin: wanda
defmodule Wanda.ConformanceTest do
  use ExUnit.Case, async: true

  alias Wanda.Conformance

  # The smallest core that satisfies transcripts/echo.jsonl. It tests the harness, not Wanda.
  defmodule Echo do
    @behaviour Wanda.Conformance.Core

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

  defmodule Broken do
    @behaviour Wanda.Conformance.Core

    @impl true
    def new, do: :idle

    @impl true
    def step(_state, %{"type" => "input"}), do: raise("boom")
    def step(_state, _event), do: :nothing
  end

  test "a core that raises or answers in the wrong shape is a mismatch, not a crash" do
    {:ok, [first, second]} = Conformance.load(@echo)

    assert {:error, %{line: 1, actual: {:crash, {:error, %RuntimeError{}}}}} =
             Conformance.run([first], Broken)

    assert {:error, %{line: 2, actual: {:crash, {:bad_return, :nothing}}}} =
             Conformance.run([second], Broken)
  end

  for {name, text} <- [
        empty: "\n",
        not_json: "{",
        extra_key: ~s({"event": {"type": "a"}, "effects": [], "note": 1}),
        untyped_event: ~s({"event": {}, "effects": []}),
        untyped_effect: ~s({"event": {"type": "a"}, "effects": [{}]}),
        empty_type: ~s({"event": {"type": ""}, "effects": []}),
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
