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
      prefix = String.pad_leading("#{number}", 2, "0")

      assert Enum.any?(
               @names,
               &(Regex.match?(~r/^#{prefix}(-|[a-z]-)/, &1) and shows?(number, steps(&1)))
             ),
             "no transcript shows invariant #{number}"
    end
  end

  # What a transcript has to hold to count for an invariant: its name alone shows nothing. The
  # test of each transcript shows that the core does answer this way.
  # (1)/(2) are shown by one batch: its own results, in order, holding such a row.
  defp shows?(1, steps),
    do: Enum.any?(batch_results(rows(steps)), &Enum.any?(&1, &(&1["status"] == "not_executed")))

  defp shows?(2, steps),
    do:
      Enum.any?(
        batch_results(rows(steps)),
        &(Enum.any?(&1, &(&1["status"] == "may_have_had_effects")) and
            Enum.any?(&1, &(&1["status"] == "not_executed")))
      )

  defp shows?(3, steps) do
    at =
      Enum.find_index(steps, fn {event, _out} ->
        event["body"]["stop"] == "length" and event["body"]["calls"] != []
      end)

    seg = if at, do: segment(steps, at), else: []

    not is_nil(at) and effects(seg, "tool.execute") == [] and
      Enum.any?(rows(seg), &(&1["why"] == "reply_cut"))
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

    seg = if at, do: Enum.with_index(segment(steps, at), &(&1 + at)), else: []

    # The same id must run and then settle, both before the next open reuses it.
    ran_at =
      for {{_e, out}, index} <- seg,
          body <- effects([{nil, out}], "tool.execute"),
          call <- body["calls"],
          call["id"] in ids,
          do: {call["id"], index}

    settled? =
      Enum.any?(ran_at, fn {id, exec_at} ->
        Enum.any?(seg, fn {{_e, out}, index} ->
          index >= exec_at and
            Enum.any?(rows([{nil, out}]), &(&1["id"] == id and &1["status"] in ["ok", "failed"]))
        end)
      end)

    ids != [] and ran_at != [] and settled?
  end

  # An acknowledgement that is not the one waited for starts nothing, and the step it delayed
  # still runs after it. The pending append is the nearest journal.append before the wrong_ack:
  # the wrong ack itself names a different n, no ack for the pending n intervenes, nothing runs
  # between that append and the correct ack, and the execution is in the correct ack's own step.
  defp shows?(5, steps) do
    at =
      Enum.find_index(steps, fn {event, out} ->
        event["type"] == "journal.ack" and
          Enum.any?(effects([{nil, out}], "error"), &(&1["reason"] == "wrong_ack"))
      end)

    pending_at =
      if at do
        at
        |> then(&Enum.take(steps, &1))
        |> Enum.with_index()
        |> Enum.reverse()
        |> Enum.find_value(fn {{_event, out}, index} ->
          case effects([{nil, out}], "journal.append") do
            [%{"n" => n, "rows" => rows} | _] -> {index, n, rows}
            _ -> nil
          end
        end)
      end

    case {at, pending_at} do
      {at, {append_at, n, rows}} when is_integer(at) ->
        wrong_n = elem(Enum.at(steps, at), 0)["body"]["n"]

        ack_rel =
          Enum.find_index(Enum.drop(steps, at + 1), fn {event, _out} ->
            event["type"] == "journal.ack" and event["body"]["n"] == n
          end)

        ids =
          for %{"row" => "assistant", "calls" => calls} <- rows, call <- calls, do: call["id"]

        acked_between? =
          Enum.any?(between(steps, append_at + 1, at - 1), fn {event, _out} ->
            event["type"] == "journal.ack" and event["body"]["n"] == n
          end)

        # No other append may intervene: the nearest append before the wrong ack must still
        # be the pending one, not one superseded by a later append that was never acked.
        other_append_between? =
          Enum.any?(between(steps, append_at + 1, at - 1), fn {_event, out} ->
            effects([{nil, out}], "journal.append") != []
          end)

        # Everything after the pending append and before the correct ack's own step,
        # excluding the wrong_ack step itself (at) when no correct ack follows.
        ack_at = if(ack_rel, do: at + 1 + ack_rel, else: at + 1)
        ran_hi = if(ack_rel, do: ack_at - 1, else: at - 1)

        ran_between? =
          effects(between(steps, append_at + 1, ran_hi), "tool.execute") != []

        exec_ids =
          if ack_rel,
            do:
              Enum.flat_map(
                effects([Enum.at(steps, at + 1 + ack_rel)], "tool.execute"),
                &Enum.map(&1["calls"] || [], fn call -> call["id"] end)
              ),
            else: []

        wrong_n != n and not acked_between? and not other_append_between? and ack_rel != nil and
          ids != [] and exec_ids != [] and Enum.all?(exec_ids, &(&1 in ids)) and not ran_between?

      _ ->
        false
    end
  end

  # An input came while a call ran (after its tool.execute, before its tool.result),
  # and that input's own row was journalled after that call's result row.
  defp shows?(6, steps) do
    tool_at = Enum.find_index(steps, fn {_event, out} -> has?(out, "tool.execute") end)

    with tool_at when is_integer(tool_at) <- tool_at,
         exec_ids <-
           steps
           |> Enum.at(tool_at)
           |> elem(1)
           |> then(&effects([{nil, &1}], "tool.execute"))
           |> Enum.flat_map(&(&1["calls"] || []))
           |> Enum.map(& &1["id"]),
         result_at <-
           Enum.find_index(Enum.with_index(steps), fn {{event, _o}, index} ->
             index > tool_at and event["type"] == "tool.result" and event["body"]["id"] in exec_ids
           end),
         input <-
           between(steps, tool_at + 1, (result_at || tool_at + 1) - 1)
           |> Enum.find(&match?({%{"type" => "input"}, _}, &1)) do
      journalled = rows(Enum.drop(steps, tool_at))
      result_row_at = Enum.find_index(journalled, &(&1["row"] == "result" and &1["id"] in exec_ids))

      input_row_at =
        Enum.find_index(journalled, &(&1["row"] == "input" and &1["id"] == input |> elem(0) |> Map.get("body") |> Map.get("id")))

      not is_nil(result_at) and not is_nil(result_row_at) and not is_nil(input_row_at) and
        input_row_at > result_row_at
    else
      _ -> false
    end
  end

  # Tied to the resume path: an open with resume and on_result, a note before the model
  # answers, and the turn ending after it (07b/07c), not any note anywhere.
  defp shows?(7, steps) do
    open_at =
      Enum.find_index(steps, fn {event, _out} ->
        event["type"] == "open" and event["body"]["resume"] == true and
          event["body"]["on_result"] == true
      end)

    note_at =
      if open_at,
        do:
          Enum.find_index(Enum.with_index(steps), fn {{_event, out}, index} ->
            index > open_at and Enum.any?(rows([{nil, out}]), &(&1["row"] == "note"))
          end)

    end_at =
      note_at &&
        Enum.find_index(Enum.with_index(steps), fn {{_e, out}, index} ->
          index > note_at and has?(out, "turn.end")
        end)

    # The note is the last row before that turn.end, and nothing but its
    # acknowledgement intervenes: no later model activity closes the turn.
    not is_nil(open_at) and not is_nil(note_at) and not is_nil(end_at) and
      not Enum.any?(Enum.slice(steps, (open_at + 1)..note_at//1), fn {event, _out} ->
        event["type"] == "model.done"
      end) and
      List.last(rows(Enum.take(steps, end_at)))["row"] == "note" and
      Enum.all?(between(steps, note_at + 1, end_at - 1), fn {event, _out} ->
        event["type"] == "journal.ack"
      end)
  end

  # Tied to one hook: the nearest preceding before_tool invoke for this id (accepted, no
  # same-id answer since), its args are what the nearest preceding model.done asked, the
  # rewrite differs, and the first later execution of this id runs the rewritten args.
  defp shows?(8, steps) do
    indexed = Enum.with_index(steps)

    Enum.any?(indexed, fn {{event, out}, hook_at} ->
      body = event["body"]
      id = body["id"]

      invoke =
        indexed
        |> Enum.filter(fn {{_e, o}, at} ->
          at < hook_at and
            Enum.any?(effects([{nil, o}], "hook.invoke"), &(&1["point"] == "before_tool" and &1["id"] == id))
        end)
        |> List.last()

      with true <- event["type"] == "hook.result" and is_map(body["args"]) and is_binary(id),
           {{_ie, invoke_out}, invoke_at} <- invoke,
           invoke_body <- Enum.find(effects([{nil, invoke_out}], "hook.invoke"), &(&1["id"] == id)),
           invoke_args <- if(is_map(invoke_body), do: invoke_body["args"]),
           true <- is_map(invoke_args) and invoke_args != body["args"],
           false <-
             Enum.any?(between(steps, invoke_at + 1, hook_at - 1), fn {e, _o} ->
               e["type"] == "hook.result" and e["body"]["id"] == id
             end),
           false <- Enum.any?(effects([{nil, out}], "error"), &(&1["reason"] == "unknown_call")),
           # The call as asked for: absent (no such call in that reply) is not the same as
           # asked with no args, so a missing call fails here rather than comparing nil == nil.
           asked_call <-
             indexed
             |> Enum.filter(fn {{e, _o}, at} -> at < invoke_at and e["type"] == "model.done" end)
             |> List.last()
             |> then(fn
               {{e, _o}, _at} ->
                 e["body"]["calls"] |> List.wrap() |> Enum.find(&(&1["id"] == id))

               _ ->
                 nil
             end),
           asked_args <- if(is_map(asked_call), do: asked_call["args"]),
           true <- is_map(asked_args) and asked_args == invoke_args,
           first_exec <-
             indexed
             |> Enum.drop_while(fn {_s, at} -> at <= hook_at end)
             |> Enum.find_value(nil, fn {{_e, o}, _at} ->
               effects([{nil, o}], "tool.execute")
               |> Enum.find_value(nil, fn exec ->
                 Enum.find(exec["calls"] || [], &(&1["id"] == id))
               end)
             end) do
        first_exec["args"] == body["args"]
      else
        _ -> false
      end
    end)
  end

  # (9): a pure wait was interrupted while another executed call ran to its own result.
  defp shows?(9, steps) do
    interrupted = Enum.map(effects(steps, "tool.interrupt"), & &1["id"])
    executed = for b <- effects(steps, "tool.execute"), c <- b["calls"] || [], do: c["id"]
    done = for r <- rows(steps), r["row"] == "result" and r["status"] in ["ok", "failed"], do: r["id"]

    Enum.any?(interrupted, fn id -> Enum.any?(executed -- [id], &(&1 in done)) end)
  end

  # (10): what turn.end names unadmitted was never admitted as an input row.
  defp shows?(10, steps) do
    admitted = for r <- rows(steps), r["row"] == "input", do: r["id"]

    Enum.any?(effects(steps, "turn.end"), fn body ->
      body["unadmitted"] != [] and Enum.all?(body["unadmitted"], &(&1 not in admitted))
    end)
  end

  # An emitted delta is left unanswered, and later events are still taken: the model
  # finishes its reply after the emit and the turn ends, with no error on the way.
  defp shows?(11, steps) do
    at = Enum.find_index(steps, fn {_event, out} -> has?(out, "event.emit") end)

    end_at =
      at &&
        Enum.find_index(Enum.with_index(steps), fn {{_e, out}, index} ->
          index > at and has?(out, "turn.end")
        end)

    not is_nil(at) and not is_nil(end_at) and effects(Enum.drop(steps, at + 1), "error") == [] and
      Enum.any?(between(steps, at + 1, end_at - 1), fn {event, _out} ->
        event["type"] == "model.done"
      end)
  end

  # (12): an open's own unfinished call settles unknown in its segment, before its
  # turn.end, and that id is never executed in the segment.
  defp shows?(12, steps) do
    Enum.any?(Enum.with_index(steps), fn {{event, _out}, open_at} ->
      unfinished = event["body"]["unfinished"]

      if event["type"] == "open" and is_list(unfinished) do
        ids = Enum.map(unfinished, & &1["id"])
        seg = segment(steps, open_at)
        unknown = for r <- rows(seg), r["id"] in ids and r["status"] == "unknown", do: r["id"]
        executed = for b <- effects(seg, "tool.execute"), c <- b["calls"] || [], do: c["id"]

        unknown != [] and Enum.all?(unknown, &(&1 not in executed)) and
          effects(seg, "turn.end") != []
      end
    end)
  end

  # The steps from `lo` to `hi`, both counted from 0 and both included, or none when the
  # range is empty or inverted (an answer right after its invoke, say).
  defp between(steps, lo, hi) when lo <= hi, do: Enum.slice(steps, lo..hi//1)
  defp between(_steps, _lo, _hi), do: []

  # The rows journalled before the turn ended, in the order they were written.
  defp rows_before_turn_end(steps) do
    steps
    |> Enum.flat_map(fn {_event, out} -> out end)
    |> Enum.take_while(&(&1["type"] != "turn.end"))
    |> then(&rows([{nil, &1}]))
  end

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

  # A result with no preceding assistant in this stream is unpaired (SPEC 5.2 (1));
  # leading results for an open's unfinished calls are dropped before this check.
  defp paired?([%{"row" => "result"} | _rest]), do: false

  defp paired?([_row | rest]), do: paired?(rest)

  # The steps from `at` up to (not including) the next open: a later turn reusing an
  # id is outside this reply's proof.
  defp segment(steps, at) do
    hi =
      Enum.find_value(Enum.with_index(steps), fn {{event, _out}, index} ->
        if index > at and event["type"] == "open", do: index
      end) || length(steps)

    Enum.slice(steps, at..(hi - 1)//1)
  end

  # Each assistant row's own result rows (by position and id), in order.
  defp batch_results([]), do: []

  defp batch_results([%{"row" => "assistant", "calls" => calls} | rest]) when is_list(calls) do
    results = Enum.take(rest, length(calls))

    if Enum.map(results, &{&1["row"], &1["id"]}) == Enum.map(calls, &{"result", &1["id"]}),
      do: [results | batch_results(Enum.drop(rest, length(calls)))],
      else: batch_results(rest)
  end

  defp batch_results([_row | rest]), do: batch_results(rest)

  # Every open's unfinished results taken out, not only the first matching open:
  # rows are tagged by their step, and each open strips the first rows of its own
  # stream when they are exactly its unfinished results (matched as a set).
  defp after_unfinished(steps, _journalled) do
    tagged =
      steps
      |> Enum.with_index()
      |> Enum.flat_map(fn {{_event, out}, at} -> Enum.map(rows([{nil, out}]), &{at, &1}) end)

    opens =
      for {{event, _out}, at} <- Enum.with_index(steps),
          event["type"] == "open",
          unfinished = event["body"]["unfinished"],
          is_list(unfinished) and unfinished != [],
          do: {at, Enum.map(unfinished, & &1["id"])}

    opens
    |> Enum.reduce(tagged, fn {at, ids}, acc ->
      {before_at, from_at} = Enum.split_with(acc, &(elem(&1, 0) < at))
      {prefix, rest} = Enum.split(from_at, length(ids))

      if Enum.sort(Enum.map(prefix, &elem(&1, 1)["id"])) == Enum.sort(ids) and
           Enum.all?(prefix, &(elem(&1, 1)["row"] == "result")),
        do: before_at ++ rest,
        else: acc
    end)
    |> Enum.map(&elem(&1, 1))
  end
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
      assert paired?(after_unfinished(steps(name), journalled)), "a call without its one result"

      # SPEC 5.2 (7): a turn that ended does not end on a result. The row that counts is
      # the last one written before turn.end, not whatever a later step may have written.
      assert List.last(rows_before_turn_end(steps(name)))["row"] != "result"

      replayed = Enum.flat_map(play(name), fn {_event, _expected, frames} -> frames end)
      assert replayed == written
    end
  end
end
