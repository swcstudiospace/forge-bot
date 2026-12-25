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
      {"hook.result", %{"stop" => false, "args" => large}},
      {"hook.result", %{"stop" => false, "args" => large}}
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

  test "there is a transcript for each invariant of SPEC 5.2" do
    for number <- 1..12 do
      prefix = String.pad_leading("#{number}", 2, "0") <> "-"
      assert Enum.any?(@names, &String.starts_with?(&1, prefix)), "no transcript #{prefix}"
    end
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

      replayed = Enum.flat_map(play(name), fn {_event, _expected, frames} -> frames end)
      assert replayed == written
    end
  end
end
