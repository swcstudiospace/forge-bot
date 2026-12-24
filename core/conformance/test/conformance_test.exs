# Origin: wanda
defmodule Wanda.ConformanceTest do
  @moduledoc """
  Plays each recorded transcript against the core binary. A transcript is one JSON object per line:
  `{"in": {...}}` is an event that the host sends, and the `{"out": {...}}` lines after it are all
  that the core answers, in order. Lines that start with `#` say what the transcript shows.
  """
  use ExUnit.Case, async: true

  alias Wanda.{CorePort, Envelope}

  @run_id "run-1"
  @transcripts Path.expand("core/conformance/transcripts")
  @names @transcripts
         |> File.ls!()
         |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
         |> Enum.sort()

  # The closed set of docs/SPEC.md section 4.
  @reasons ~w(text_response interrupted stopped_by_hook budget_exhausted iteration_limit
              output_limit incomplete_response policy_refused approval_refused provider_failed
              goal_completed goal_paused goal_budget_exhausted goal_stale)

  # A Rattle binary needs AVX2. Without it, it runs under QEMU's processor.
  defp start do
    core = Path.expand("core/main/wanda_core")

    {executable, args} =
      if File.read!("/proc/cpuinfo") =~ ~r/\bavx2\b/,
        do: {core, []},
        else: {System.find_executable("qemu-x86_64"), ["-cpu", "max", core]}

    {:ok, port} = CorePort.open(executable, args)
    port
  end

  # The events of a transcript, each with what the core has to answer to it.
  defp steps(name) do
    @transcripts
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> Enum.map(&JSON.decode!/1)
    |> Enum.reduce([], fn
      %{"in" => event}, steps -> [{event, []} | steps]
      %{"out" => effect}, [{event, effects} | steps] -> [{event, [effect | effects]} | steps]
    end)
    |> Enum.map(fn {event, effects} -> {event, Enum.reverse(effects)} end)
    |> Enum.reverse()
  end

  defp event_frame(event, seq) do
    {:ok, frame} =
      Envelope.encode(%{
        seq: seq,
        type: event["type"],
        run_id: Map.get(event, "run_id", @run_id),
        body: event["body"]
      })

    frame
  end

  defp next(port) do
    assert {:ok, frame} = CorePort.receive_frame(port, 30_000)
    frame
  end

  # Sends one event and takes every frame that answers it. An echo, which the core answers in any
  # state, marks the end: a frame that the transcript does not list would arrive before it.
  defp answers(port, event, seq) do
    :ok = CorePort.send_frame(port, event_frame(event, seq))
    probe = event_frame(%{"type" => "echo", "body" => %{"probe" => seq}}, seq + 1_000_000)
    :ok = CorePort.send_frame(port, probe)

    Stream.repeatedly(fn -> next(port) end)
    |> Enum.take_while(&(&1 != probe))
  end

  # Every frame that the core writes while it is given a transcript's events.
  defp play(name) do
    port = start()

    frames =
      name
      |> steps()
      |> Enum.with_index()
      |> Enum.map(fn {{event, expected}, seq} -> {event, expected, answers(port, event, seq)} end)

    CorePort.close(port)
    frames
  end

  defp decode!(frame) do
    assert {:ok, envelope} = Envelope.decode(frame)
    envelope
  end

  # Too large to record: two rewrites that are each within the limit and together over it.
  test "a hook cannot rewrite a batch past its limit" do
    port = start()
    large = %{"path" => String.duplicate("a", 400_000)}
    tool = %{"name" => "write", "class" => "write", "decision" => "allow"}
    call = fn id -> %{"id" => id, "name" => "write", "args" => %{}} end

    events = [
      {"open", %{"tools" => [tool], "max_model_calls" => 2, "hooks" => ["before_tool"]}},
      {"input", %{"id" => "u1", "lane" => "steering", "source" => "operator", "content" => ""}},
      {"journal.ack", %{"n" => 0}},
      {"model.done", %{"stop" => "tool_use", "calls" => [call.("a"), call.("b")]}},
      {"hook.result", %{"id" => "a", "stop" => false, "args" => large}},
      {"hook.result", %{"id" => "b", "stop" => false, "args" => large}}
    ]

    last =
      events
      |> Enum.with_index()
      |> Enum.map(fn {{type, body}, seq} ->
        answers(port, %{"type" => type, "body" => body}, seq)
      end)
      |> List.last()

    assert [%{type: "journal.append", body: %{"rows" => [%{"calls" => [first, second]}]}}] =
             Enum.map(last, &decode!/1)

    assert first["args"] == large
    assert second["args"] == %{}
    CorePort.close(port)
  end

  # Sent as written: a map cannot hold a name twice.
  test "arguments with unreadable names settle their own call and no other" do
    port = start()
    tool = %{"name" => "write", "class" => "write", "decision" => "allow"}

    for {{type, body}, seq} <-
          Enum.with_index([
            {"open", %{"tools" => [tool], "max_model_calls" => 2}},
            {"input",
             %{"id" => "u1", "lane" => "steering", "source" => "operator", "content" => ""}},
            {"journal.ack", %{"n" => 0}}
          ]) do
      answers(port, %{"type" => type, "body" => body}, seq)
    end

    calls =
      ~s([{"id":"a","name":"write","args":{"path":"x","path":"y"}},) <>
        ~s({"id":"b","name":"write","args":{"pat\\u0068":"x"}},) <>
        ~s({"id":"c","name":"write","args":{"path":"x"}}])

    :ok =
      CorePort.send_frame(
        port,
        ~s({"v":1,"seq":3,"type":"model.done","run_id":"#{@run_id}",) <>
          ~s("body":{"stop":"tool_use","calls":#{calls}}})
      )

    assert %{type: "journal.append"} = decode!(next(port))

    assert [%{type: "tool.execute", body: %{"calls" => [%{"id" => "c"}]}}] =
             port
             |> answers(%{"type" => "journal.ack", "body" => %{"n" => 1}}, 4)
             |> Enum.map(&decode!/1)

    result = %{"id" => "c", "ok" => true, "content" => ""}

    assert [%{body: %{"rows" => rows}}] =
             port
             |> answers(%{"type" => "tool.result", "body" => result}, 5)
             |> Enum.map(&decode!/1)

    assert Enum.map(rows, &{&1["id"], &1["status"], &1["why"]}) == [
             {"a", "not_executed", "bad_arguments"},
             {"b", "not_executed", "bad_arguments"},
             {"c", "ok", nil}
           ]

    CorePort.close(port)
  end

  test "a transcript shows each invariant of SPEC 5.2" do
    for number <- 1..12 do
      prefix = String.pad_leading("#{number}", 2, "0") <> "-"

      assert Enum.any?(
               @names,
               &(String.starts_with?(&1, prefix) and shows?(number, steps(&1)))
             ),
             "no transcript shows invariant #{number}"
    end
  end

  # What a transcript has to hold to count for an invariant: its name alone shows nothing. The
  # test of each transcript shows that the core does answer this way.
  defp shows?(1, steps), do: Enum.any?(rows(steps), &(&1["status"] == "not_executed"))

  defp shows?(2, steps),
    do:
      Enum.any?(rows(steps), &(&1["status"] == "may_have_had_effects")) and
        Enum.any?(rows(steps), &(&1["status"] == "not_executed"))

  defp shows?(3, steps) do
    at =
      Enum.find_index(steps, fn {event, _out} ->
        event["body"]["stop"] == "length" and event["body"]["calls"] != []
      end)

    not is_nil(at) and effects(Enum.drop(steps, at), "tool.execute") == [] and
      Enum.any?(rows(steps), &(&1["why"] == "reply_cut"))
  end

  defp shows?(4, steps) do
    at =
      Enum.find_index(steps, fn {event, _out} ->
        event["body"]["stop"] == "end" and event["body"]["calls"] != []
      end)

    ids =
      if at,
        do: Enum.map(Enum.at(steps, at) |> elem(0) |> Map.get("body") |> Map.get("calls") || [], & &1["id"]),
        else: []

    ran =
      for body <- effects(if(at, do: Enum.drop(steps, at), else: []), "tool.execute"),
          call <- body["calls"],
          do: call["id"]

    settled =
      for row <- rows(steps), row["id"] in ids and row["status"] in ["ok", "failed"], do: row["id"]

    ids != [] and Enum.any?(ids, &(&1 in ran)) and Enum.any?(ids, &(&1 in settled))
  end

  # An acknowledgement that is not the one waited for starts nothing, and the step it delayed
  # still runs after it.
  defp shows?(5, steps) do
    at =
      Enum.find_index(steps, fn {_event, out} ->
        Enum.any?(effects([{nil, out}], "error"), &(&1["reason"] == "wrong_ack"))
      end)

    pending =
      if at do
        steps
        |> Enum.take(at)
        |> Enum.reverse()
        |> Enum.find_value(fn {_event, out} ->
          case effects([{nil, out}], "journal.append") do
            [%{"n" => n, "rows" => rows} | _] -> {n, rows}
            _ -> nil
          end
        end)
      end

    case {at, pending} do
      {at, {n, rows}} when is_integer(at) ->
        ack_at =
          Enum.find_index(Enum.drop(steps, at + 1), fn {event, _out} ->
            event["type"] == "journal.ack" and event["body"]["n"] == n
          end)

        ids =
          for %{"row" => "assistant", "calls" => calls} <- rows, call <- calls, do: call["id"]

        ack_at != nil and ids != [] and
          effects(Enum.take(steps, at + 1 + ack_at), "tool.execute") == [] and
          Enum.any?(
            effects([Enum.at(steps, at + 1 + ack_at)], "tool.execute"),
            &Enum.all?(ids, fn id -> Enum.any?(&1["calls"] || [], &(&1["id"] == id)) end)
          )

      _ ->
        false
    end
  end

  # An input came while a call ran, and its row was journalled after that call's result row.
  defp shows?(6, steps) do
    tool_at = Enum.find_index(steps, fn {_event, out} -> has?(out, "tool.execute") end)
    running = if tool_at, do: Enum.drop(steps, tool_at), else: []
    journalled = rows(running)
    result_at = Enum.find_index(journalled, &(&1["row"] == "result"))
    input_row_at = Enum.find_index(journalled, &(&1["row"] == "input"))

    not is_nil(tool_at) and Enum.any?(events(running), &(&1["type"] == "input")) and
      not is_nil(result_at) and not is_nil(input_row_at) and input_row_at > result_at
  end

  defp shows?(7, steps), do: Enum.any?(rows(steps), &(&1["row"] == "note"))

  defp shows?(8, steps) do
    indexed = Enum.with_index(steps)

    Enum.any?(indexed, fn {{event, _out}, hook_at} ->
      body = event["body"]

      asked_before =
        for {{asked_event, _}, at} <- indexed, at < hook_at, asked_event["type"] == "model.done",
            call <- asked_event["body"]["calls"] || [], call["id"] == body["id"],
            do: call["args"]

      ran_after =
        for {{_event, _}, at} <- indexed, at > hook_at,
            exec <- effects([elem(Enum.at(steps, at), 1) |> then(&{nil, &1})], "tool.execute"),
            call <- exec["calls"] || [],
            do: {call["id"], call["args"]}

      event["type"] == "hook.result" and is_map(body["args"]) and
        Enum.any?(asked_before, &(&1 != body["args"])) and
        {body["id"], body["args"]} in ran_after
    end)
  end

  defp shows?(9, steps), do: effects(steps, "tool.interrupt") != []
  defp shows?(10, steps), do: Enum.any?(effects(steps, "turn.end"), &(&1["unadmitted"] != []))

  # An emitted delta is left unanswered, and later events are still taken: the model
  # finishes its reply after the emit and the turn ends, with no error on the way.
  defp shows?(11, steps) do
    at = Enum.find_index(steps, fn {_event, out} -> has?(out, "event.emit") end)
    rest = if at, do: Enum.drop(steps, at + 1), else: []

    not is_nil(at) and rest != [] and effects(rest, "error") == [] and
      Enum.any?(events(rest), &(&1["type"] == "model.done")) and
      effects(steps, "turn.end") != []
  end

  defp shows?(12, steps),
    do:
      Enum.any?(rows(steps), &(&1["status"] == "unknown")) and
        effects(steps, "tool.execute") == []

  defp events(steps), do: Enum.map(steps, &elem(&1, 0))
  defp has?(out, type), do: Enum.any?(out, &(&1["type"] == type))

  defp effects(steps, type),
    do: for({_event, out} <- steps, %{"type" => ^type, "body" => body} <- out, do: body)

  defp rows(steps), do: Enum.flat_map(effects(steps, "journal.append"), & &1["rows"])

  # SPEC 5.2 (1) and (6): the rows after a reply are its results, one for each call, in order.
  defp paired?([%{"row" => "assistant", "calls" => calls} | rest]) when is_list(calls) do
    results = Enum.take(rest, length(calls))

    if length(results) == length(calls) and
         Enum.map(results, &{Map.get(&1, "row"), Map.get(&1, "id")}) ==
           Enum.map(calls, &{"result", Map.get(&1, "id")}) do
      paired?(Enum.drop(rest, length(calls)))
    else
      false
    end
  end

  # An assistant row with no calls list is not a row to skip: it breaks the pairing.
  defp paired?([%{"row" => "assistant"} | _rest]), do: false

  defp paired?([_row | rest]), do: paired?(rest)
  defp paired?([]), do: true

  # Plays events that are too large or too many to record, and gives what answers the last one.
  defp last_answer(port, events) do
    events
    |> Enum.with_index()
    |> Enum.map(fn {{type, body}, seq} ->
      answers(port, %{"type" => type, "body" => body}, seq)
    end)
    |> List.last()
    |> Enum.map(&decode!/1)
  end

  defp opening(tool),
    do: [
      {"open", %{"tools" => [tool], "max_model_calls" => 2}},
      {"input", %{"id" => "u1", "lane" => "steering", "source" => "operator", "content" => ""}},
      {"journal.ack", %{"n" => 0}}
    ]

  test "a reply that repeats a call id is refused whole" do
    port = start()
    tool = %{"name" => "write", "class" => "write", "decision" => "allow"}
    call = %{"id" => "a", "name" => "write", "args" => %{}}
    reply = {"model.done", %{"stop" => "tool_use", "calls" => [call, call]}}

    assert [%{type: "error", body: %{"reason" => "invalid_event"}}] =
             last_answer(port, opening(tool) ++ [reply])

    CorePort.close(port)
  end

  # The names are compared with each other, so their count is bounded.
  test "arguments with too many names settle their call as bad" do
    port = start()
    tool = %{"name" => "write", "class" => "write", "decision" => "allow"}

    call = fn id, names ->
      %{"id" => id, "name" => "write", "args" => Map.new(1..names, &{"k#{&1}", 0})}
    end

    events = [
      {"model.done", %{"stop" => "tool_use", "calls" => [call.("a", 1025), call.("b", 1024)]}},
      {"journal.ack", %{"n" => 1}},
      {"tool.result", %{"id" => "b", "ok" => true, "content" => ""}}
    ]

    assert [%{type: "journal.append", body: %{"rows" => rows}}] =
             last_answer(port, opening(tool) ++ events)

    assert Enum.map(rows, &{&1["id"], &1["status"], &1["why"]}) == [
             {"a", "not_executed", "bad_arguments"},
             {"b", "ok", nil}
           ]

    CorePort.close(port)
  end

  test "an edit check past its limits does not fit, and one run must hold a part" do
    port = start()
    edits = for line <- 0..256, do: [line, line + 1]
    over = %{"lines" => 300, "shown" => [[0, 300]], "edits" => edits}
    touching = %{"lines" => 9, "shown" => [[0, 3], [3, 6]], "edits" => [[1, 5]]}

    assert [%{type: "error", body: %{"reason" => "invalid_event"}}] =
             last_answer(port, [{"edit.check", over}])

    # The host sends runs joined; two runs that touch were not joined, so the part that needs
    # both is refused at the first line past the run that held its start.
    assert [%{type: "edit.refused", body: refusal}] =
             port
             |> answers(%{"type" => "edit.check", "body" => touching}, 1)
             |> Enum.map(&decode!/1)

    assert refusal == %{"reason" => "unseen_lines", "edit" => 0, "line" => 3}

    CorePort.close(port)
  end

  for name <- @names do
    test "#{name} holds, and replays to the same bytes" do
      name = unquote(name)
      played = play(name)

      for {event, expected, frames} <- played do
        got = Enum.map(frames, &decode!/1)

        assert Enum.map(got, &%{"type" => &1.type, "body" => &1.body}) == expected,
               "after #{JSON.encode!(event)}"

        run_id = Map.get(event, "run_id", @run_id)
        assert Enum.all?(got, &(&1.run_id == run_id))
      end

      written = Enum.flat_map(played, fn {_event, _expected, frames} -> frames end)

      # The core numbers its own frames from 0 without a gap.
      assert Enum.map(written, &decode!(&1).seq) == Enum.to_list(0..(length(written) - 1)//1)

      # A turn ends once, with one reason from the closed set.
      ends = written |> Enum.map(&decode!/1) |> Enum.filter(&(&1.type == "turn.end"))
      assert length(ends) == 1
      assert Enum.all?(ends, &(&1.body["reason"] in @reasons))

      journalled = rows(steps(name))
      assert paired?(journalled), "a call without its one result"

      # SPEC 5.2 (7): a turn that ended does not end on a result.
      assert List.last(journalled)["row"] != "result"

      replayed = Enum.flat_map(play(name), fn {_event, _expected, frames} -> frames end)
      assert replayed == written
    end
  end
end
