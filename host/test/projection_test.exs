# Origin: wanda
defmodule Wanda.ProjectionTest do
  use ExUnit.Case, async: true

  alias Wanda.Projection

  @ends MapSet.new(["finish"])

  defp state(entries), do: Projection.build([%{seq: 0, at: 1, entries: entries}])

  defp accepted(id, lane \\ "steering"),
    do: %{
      "kind" => "accepted",
      "id" => id,
      "lane" => lane,
      "source" => "operator",
      "content" => id
    }

  defp turn(entries),
    do: [accepted("u1"), %{"kind" => "turn_started", "run_id" => "s.1"}] ++ entries

  defp admitted(id),
    do: %{
      "kind" => "input",
      "id" => id,
      "lane" => "steering",
      "source" => "operator",
      "content" => id
    }

  defp assistant(calls, stop \\ "tool_use"),
    do: %{"kind" => "assistant", "calls" => calls, "text" => "", "stop" => stop}

  defp call(id, name \\ "write"), do: %{"id" => id, "name" => name, "args" => %{}}

  defp result(id, status),
    do: %{"kind" => "result", "id" => id, "name" => "write", "status" => status}

  test "a later input with a queued id takes its place at the back" do
    queue = state([accepted("a"), accepted("b"), accepted("a", "follow_up")]).queue
    assert Enum.map(queue, &{&1["id"], &1["lane"]}) == [{"b", "steering"}, {"a", "follow_up"}]
  end

  test "an admitted input leaves the queue and joins the context" do
    state = state(turn([admitted("u1")]))
    assert state.queue == []
    assert [%{"role" => "user", "content" => "u1"}] = Projection.context(state)
    assert Projection.next(state, @ends) == {:open, true, []}
  end

  test "calls without results are reported with what is known of each" do
    entries =
      turn([
        admitted("u1"),
        assistant([call("a"), call("b"), call("c")]),
        %{"kind" => "started", "id" => "a"},
        %{"kind" => "outcome", "id" => "a", "ok" => true, "content" => "done"},
        %{"kind" => "started", "id" => "b"}
      ])

    assert Projection.next(state(entries), @ends) ==
             {:open, true,
              [
                %{"id" => "a", "name" => "write", "started" => true, "ok" => true},
                %{"id" => "b", "name" => "write", "started" => true},
                %{"id" => "c", "name" => "write", "started" => false}
              ]}
  end

  test "results are answered by the model, unless a tool ended the turn" do
    plain = turn([admitted("u1"), assistant([call("a")]), result("a", "ok")])
    assert Projection.next(state(plain), @ends) == {:open, true, []}

    ended = turn([admitted("u1"), assistant([call("a", "finish")]), result("a", "ok")])
    assert Projection.next(state(ended), @ends) == {:close, "text_response"}

    failed = turn([admitted("u1"), assistant([call("a", "finish")]), result("a", "failed")])
    assert Projection.next(state(failed), @ends) == {:open, true, []}
  end

  test "a tail of results is told apart, for the note that closes the turn" do
    tail = turn([admitted("u1"), assistant([call("a")]), result("a", "ok")])
    assert Projection.on_result?(state(tail))

    refute Projection.on_result?(state(turn([admitted("u1")])))
    refute Projection.on_result?(state(tail ++ [%{"kind" => "note", "reason" => "interrupted"}]))
    refute Projection.on_result?(state([accepted("a")]))
  end

  test "a turn that was answered or noted only has to be closed" do
    answered = turn([admitted("u1"), assistant([], "end")])
    assert Projection.next(state(answered), @ends) == {:close, "text_response"}

    cut = turn([admitted("u1"), assistant([], "length")])
    assert Projection.next(state(cut), @ends) == {:close, "output_limit"}

    noted = turn([admitted("u1"), %{"kind" => "note", "reason" => "interrupted"}])
    assert Projection.next(state(noted), @ends) == {:close, "interrupted"}
  end

  test "a queue waits after a turn that did not finish, until the next input" do
    ended = %{"kind" => "turn_ended", "reason" => "provider_failed"}
    held = state(turn([admitted("u1"), accepted("f1", "follow_up"), ended]))
    assert Projection.next(held, @ends) == :idle
    refute Projection.pending?(held)

    again = state(turn([admitted("u1"), ended, accepted("u2")]))
    assert Projection.pending?(again)
  end

  test "a suspended or given up session takes up nothing new" do
    assert Projection.pending?(state([accepted("a")]))
    refute Projection.pending?(state([accepted("a"), %{"kind" => "suspended"}]))
    refute Projection.pending?(state([accepted("a"), %{"kind" => "gave_up"}]))
  end

  test "attempts that never came to rest are failures, until a stable one" do
    busy = %{"kind" => "busy"}
    assert state([busy, busy, busy]).failures == 3
    assert state([busy, busy, %{"kind" => "rest"}]).failures == 1
    assert state([busy, busy, %{"kind" => "stable"}]).failures == 0
  end

  test "an admitted input is remembered by its id in the context, a queued one is not" do
    state = state(turn([admitted("u1")]))
    assert Enum.any?(state.messages, &(&1["role"] == "user" and &1["id"] == "u1"))
    refute Enum.any?(state([accepted("a")]).messages, &(&1["id"] == "a"))
  end

  test "an admitted input keeps lane/source from its row when accepted lacks them" do
    legacy_accepted = %{"kind" => "accepted", "id" => "u1", "content" => "u1"}
    entries = [legacy_accepted, %{"kind" => "turn_started", "run_id" => "s.1"}, admitted("u1")]
    [message] = Projection.context(state(entries))
    assert message["lane"] == "steering" and message["source"] == "operator"
  end

  test "a kind that this version does not know changes nothing" do
    entries = turn([admitted("u1")])
    newer = entries ++ [%{"kind" => "compacted", "upto" => 3}]
    commits = [%{seq: 0, at: 1, entries: newer}]

    assert Projection.load(commits) == {:ok, state(entries)}
  end

  test "a journal that is not commits at all is corrupt, not a crash" do
    assert Projection.load(:not_commits) == {:error, :corrupt}
    assert Projection.load([%{seq: 0, at: 1, entries: 123}]) == {:error, :corrupt}
  end

  @tag :capture_log
  test "a known kind that fits no state is corrupt, and logged" do
    commits = [%{seq: 0, at: 1, entries: [%{"kind" => "started", "id" => "x"}]}]

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Projection.load(commits) == {:error, :corrupt}
      end)

    assert log =~ "does not add up to a session"
  end

  test "every batch of a turn is kept by id, and the last turn's inputs until the next turn" do
    entries =
      turn([
        admitted("u1"),
        assistant([call("a", "read")]),
        result("a", "ok"),
        assistant([call("b", "write")])
      ])

    state = state(entries)
    assert state.turn.calls == %{"a" => "read", "b" => "write"}

    ended = state(turn([admitted("u1")]) ++ [%{"kind" => "turn_ended", "reason" => "interrupted"}])
    assert [%{"id" => "u1"}] = ended.last_turn_inputs
    assert ended.turn == nil

    restarted = state(turn([admitted("u1")]) ++ [%{"kind" => "turn_ended", "reason" => "interrupted"}, %{"kind" => "turn_started", "run_id" => "s.2"}])
    assert restarted.last_turn_inputs == []
  end

  test "a journal entry that fits no case is corrupt, not a crash" do
    commits = [%{seq: 0, at: 1, entries: [%{"kind" => "turn_ended", "reason" => "x"}, %{"kind" => "result", "id" => "a", "status" => "ok"}]}]
    assert {:error, :corrupt} = Projection.load(commits) |> elem(0) |> then(fn _ -> Projection.load(commits) end)
  end

  test "the mode and a resume hold as they were journalled" do
    mode = &%{"kind" => "mode", "mode" => &1}
    assert state([mode.("plan")]).mode == "plan"
    assert state([mode.("plan"), mode.("work")]).mode == "work"

    suspended = [accepted("a"), %{"kind" => "suspended"}, %{"kind" => "resumed"}]
    assert Projection.pending?(state(suspended))
  end
end
