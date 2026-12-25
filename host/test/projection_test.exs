# Origin: forge
defmodule Forge.ProjectionTest do
  use ExUnit.Case, async: true

  alias Forge.Projection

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

  test "the guards of a turn are counted from its journal" do
    request = %{"kind" => "model_request"}
    same = [assistant([call("a")]), result("a", "ok")]

    entries =
      turn([admitted("u1"), request] ++ same ++ [request] ++ same ++ [request, request])

    counted = Projection.counted(state(entries).turn)
    assert %{"model_calls" => 4, "repeats" => 1, "on_result" => true} = counted
    assert counted["previous"] == [%{"name" => "write", "args" => %{}}]

    empty = %{"kind" => "empty_reply"}
    assert Projection.counted(state(entries ++ [empty, empty]).turn)["nudges"] == 2

    cut = assistant([call("b")], "length")
    twice = Projection.counted(state(entries ++ [cut, cut]).turn)
    assert %{"cuts" => 2, "previous" => []} = twice

    spoken = Projection.counted(state(entries ++ [accepted("u2"), admitted("u2")]).turn)
    assert %{"previous" => [], "repeats" => 0, "model_calls" => 4} = spoken
  end

  test "a call that waits for an approval is held, with its arguments, until it starts" do
    asked = fn id -> %{"kind" => "approval_requested", "id" => id} end
    answered = &%{"kind" => "approval_answered", "id" => &1, "approved" => &2}
    base = [admitted("u1"), assistant([call("a"), call("b")]), asked.("a"), asked.("b")]

    held = state(turn(base ++ [answered.("a", true), answered.("b", false)]))
    assert [%{"id" => "a"}] = Projection.gated(held)

    assert {:open, true, [a, b]} = Projection.next(held, @ends)
    assert a == %{"id" => "a", "name" => "write", "started" => false, "args" => %{}}
    assert b == %{"id" => "b", "name" => "write", "started" => false, "refused" => true}

    started = state(turn(base ++ [%{"kind" => "started", "id" => "a"}]))
    assert [%{"id" => "b"}] = Projection.gated(started)
  end

  test "a turn in which something ran out of time holds the queue" do
    ended = %{"kind" => "turn_ended", "reason" => "text_response"}
    refute state(turn([admitted("u1"), ended])).held
    assert state(turn([admitted("u1"), %{"kind" => "expired", "of" => "tool"}, ended])).held
  end

  test "attempts that never came to rest are failures, until a stable one" do
    busy = %{"kind" => "busy"}
    assert state([busy, busy, busy]).failures == 3
    assert state([busy, busy, %{"kind" => "rest"}]).failures == 1
    assert state([busy, busy, %{"kind" => "stable"}]).failures == 0
  end
end
