# Origin: wanda
defmodule Wanda.CompactionSessionTest.Provider do
  @moduledoc """
  A model with a window, which reads the context and nothing else. It calls `write` once after
  each input. An input that starts with `recall` makes it search the history, then read the row it
  found. Every request is reported to the test, and so is one whose calls and results do not pair.

  It counts a context as its JSON bytes over four, and refuses one past `window`. `overflow` also
  has it refuse the requests that follow one input: `{:always, id}`, or `{:once, id, counter}`.
  """
  @behaviour Wanda.Provider

  @impl true
  def reply(context, _nudge, _emit, opts) do
    send(opts[:report], {:asked, context})
    unless paired?(context), do: send(opts[:report], {:unpaired, context})
    size = div(byte_size(JSON.encode!(context)), 4)

    cond do
      opts[:window] && size > opts[:window] ->
        send(opts[:report], {:overflowed, size})
        {:error, :context_overflow}

      refused?(List.last(context), opts[:overflow]) ->
        {:error, :context_overflow}

      true ->
        answer(List.last(context))
    end
  end

  @doc "Whether each call is followed by its result, and each result follows its call."
  def paired?(messages), do: paired?(messages, [])

  defp paired?([%{"role" => "tool", "id" => id} | rest], [id | pending]),
    do: paired?(rest, pending)

  defp paired?([%{"role" => "tool"} | _rest], _pending), do: false

  defp paired?([%{"role" => "assistant", "calls" => calls} | rest], []),
    do: paired?(rest, Enum.map(calls, & &1["id"]))

  defp paired?([_other | rest], []), do: paired?(rest, [])
  defp paired?(rest, pending), do: rest == [] and pending == []

  defp refused?(%{"role" => "user", "id" => id}, {:always, id}), do: true

  defp refused?(%{"role" => "user", "id" => id}, {:once, id, asks}) do
    :counters.add(asks, 1, 1)
    :counters.get(asks, 1) == 1
  end

  defp refused?(_last, _overflow), do: false

  defp answer(%{"role" => "user", "content" => "recall" <> _what}),
    do: search(%{"query" => "vault-entry:"})

  defp answer(%{"role" => "user", "id" => id}),
    do: {:ok, %{stop: "tool_use", calls: [%{name: "write", args: %{"path" => id}}]}}

  defp answer(%{"role" => "tool", "name" => "history_search", "content" => found}) do
    matches =
      for list <- Map.values(found),
          is_list(list),
          %{"role" => "tool", "row" => row} <- list,
          do: row

    case matches do
      [row | _later] -> search(%{"row" => row})
      [] -> done()
    end
  end

  defp answer(_answered), do: done()

  defp search(args),
    do: {:ok, %{stop: "tool_use", calls: [%{name: "history_search", args: args}]}}

  defp done, do: {:ok, %{stop: "end", text: "done"}}
end

defmodule Wanda.CompactionSessionTest.Summariser do
  @moduledoc "The same model, which also summarises, or fails to when `summary` is `:error`."
  @behaviour Wanda.Provider

  alias Wanda.CompactionSessionTest.Provider

  @impl true
  def reply(context, nudge, emit, opts), do: Provider.reply(context, nudge, emit, opts)

  @impl true
  def summarise(messages, max_bytes, opts) do
    send(opts[:report], {:summarised, messages, max_bytes})
    unless Provider.paired?(messages), do: send(opts[:report], {:unpaired, messages})

    case opts[:summary] do
      :error -> {:error, "no summary today"}
      text -> {:ok, text}
    end
  end
end

defmodule Wanda.CompactionSessionTest.Executor do
  @moduledoc """
  Gives each call 3,000 bytes. The result of the call for input `u1` holds the secret in its
  middle, where trimming does not keep it.
  """
  @behaviour Wanda.Executor

  @impl true
  def run(%{args: %{"path" => "u1"}}, _emit, opts) do
    half = String.duplicate("filler ", 215)
    {:ok, half <> "vault-entry: " <> opts[:secret] <> " " <> half}
  end

  def run(_call, _emit, _opts), do: {:ok, String.duplicate("filler ", 430)}
end

defmodule Wanda.CompactionSessionTest do
  @moduledoc """
  Sessions that outgrow their window, through the host and the real core (SPEC sections 6.2 and 9).
  """
  use ExUnit.Case, async: true

  alias Wanda.{Core, Host, Journal, Projection}
  alias Wanda.CompactionSessionTest.{Executor, Provider, Summariser}

  @moduletag timeout: 280_000
  @moduletag :capture_log
  @session "s1"
  @window 4_000
  @secret "MAGIC-4471-HERON"

  setup do
    root =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "compaction-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp tools do
    [
      %{"name" => "write", "class" => "write", "decision" => "allow"},
      %{"name" => "wait", "class" => "read", "decision" => "allow", "interruptible" => true}
    ]
  end

  defp host(context, opts \\ []) do
    name = :"compaction#{System.unique_integer([:positive])}"

    defaults = [
      name: name,
      root: context.root,
      core: Core.command(Path.expand("core/main/wanda_core")),
      tools: tools(),
      system: "Keep the first set of instructions.",
      window: @window,
      provider: {Provider, report: self(), window: @window},
      executor: {Executor, secret: @secret},
      backoff: {10, 100},
      recover_every_ms: 1
    ]

    {:ok, pid} = Host.start_link(Keyword.merge(defaults, opts))
    Process.unlink(pid)
    on_exit(fn -> stop(pid) end)
    {name, pid}
  end

  defp stop(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _already -> :ok
  end

  # One input, taken to the end of its turn.
  defp turn(host, id, content, reason \\ "text_response", source \\ :operator) do
    input = %{id: id, lane: :steering, source: source, content: content}
    assert Host.input(host, @session, input) == :ok

    state =
      eventually(fn ->
        {:ok, state} = Host.status(host, @session)
        if state.turn == nil and state.queue == [] and state.last_end, do: state
      end)

    assert state.last_end == reason, "turn #{id} ended #{state.last_end}"
    state
  end

  defp turns(host, numbers, padding \\ "") do
    for n <- numbers, do: turn(host, "u#{n}", "do u#{n} " <> padding)
  end

  # Long inputs are neither dropped nor trimmed, so only a cut makes room for them.
  defp long, do: String.duplicate("please ", 170)

  defp eventually(check, tries \\ 3_000) do
    cond do
      result = check.() ->
        result

      tries == 0 ->
        flunk("it did not happen")

      true ->
        Process.sleep(10)
        eventually(check, tries - 1)
    end
  end

  # The requests made of the model since this was last asked, oldest first.
  defp asked(earlier \\ []) do
    receive do
      {:asked, context} -> asked([context | earlier])
    after
      0 -> Enum.reverse(earlier)
    end
  end

  # Those that were made to answer this input, before any call.
  defp asked_for(requests, id),
    do: Enum.filter(requests, &match?(%{"role" => "user", "id" => ^id}, List.last(&1)))

  defp entries(context) do
    {:ok, commits} = Journal.read(Path.join(context.root, @session))
    Enum.flat_map(commits, & &1.entries)
  end

  defp of_kind(context, kind), do: Enum.filter(entries(context), &(&1["kind"] == kind))

  defp cuts(context), do: Enum.filter(of_kind(context, "compacted"), &Map.has_key?(&1, "cut"))

  # The bytes of the system row, which every request starts with.
  defp system_rows(requests) do
    requests
    |> Enum.map(fn [first | _rest] ->
      assert first["role"] == "system"
      JSON.encode!(first)
    end)
    |> Enum.uniq()
  end

  test "a session past its window goes on, and finds an early detail again", context do
    {host, _pid} = host(context)
    turns(host, 1..10)

    assert of_kind(context, "compacted") != []
    refute_received {:overflowed, _size}
    asked()

    turn(host, "r1", "recall what the vault held")
    [first | _rest] = requests = asked()

    # Compaction took the detail out of the context, and the search brought it back.
    refute JSON.encode!(first) =~ @secret
    last = requests |> List.last() |> List.last()
    assert %{"role" => "tool", "name" => "history_search", "status" => "ok"} = last
    assert JSON.encode!(last["content"]) =~ @secret

    # The journal keeps what the context dropped.
    assert Enum.any?(of_kind(context, "outcome"), &(JSON.encode!(&1["content"]) =~ @secret))
    refute_received {:unpaired, _context}
  end

  test "the system row never changes, and a changed tool set is announced", context do
    {host, pid} = host(context)
    turns(host, 1..8)
    before = asked()
    assert of_kind(context, "compacted") != []
    assert [row] = system_rows(before)
    names = row |> JSON.decode!() |> Map.fetch!("tools") |> Enum.map(& &1["name"])
    assert Enum.sort(names) == ["history_search", "wait", "write"]
    stop(pid)

    lookup = %{
      "name" => "lookup",
      "class" => "read",
      "decision" => "allow",
      "description" => "Looks a thing up."
    }

    {host, _pid} =
      host(context,
        tools: [hd(tools()), lookup],
        system: "Follow the second set of instructions."
      )

    turns(host, 9..14)
    later = asked()

    assert system_rows(later) == [row]
    [first | _rest] = later
    assert [%{"content" => notice}] = Enum.filter(first, &(&1["role"] == "notice"))
    assert notice =~ "lookup"
    assert notice =~ "Follow the second set of instructions."
    assert notice =~ "wait"

    # Announced once, and still there after what came before it was compacted.
    assert length(of_kind(context, "notice")) == 1
    assert length(of_kind(context, "prefix")) == 1
    assert Enum.any?(List.last(later), &(&1["role"] == "notice"))
    refute_received {:unpaired, _context}
  end

  test "one overflow is asked again, smaller, and the turn completes", context do
    asks = :counters.new(1, [:atomics])

    {host, _pid} =
      host(context,
        window: 100_000,
        provider: {Provider, report: self(), overflow: {:once, "u4", asks}}
      )

    turns(host, 1..3)
    assert of_kind(context, "compacted") == []
    asked()
    turns(host, 4..4)

    assert [refused, again] = asked_for(asked(), "u4")
    assert byte_size(JSON.encode!(again)) < byte_size(JSON.encode!(refused))
    assert system_rows([refused, again]) |> length() == 1
    assert of_kind(context, "compacted") != []
    refute_received {:unpaired, _context}
  end

  test "a second overflow ends the turn, after two asks", context do
    {host, _pid} =
      host(context,
        window: 100_000,
        provider: {Provider, report: self(), overflow: {:always, "u4"}}
      )

    turns(host, 1..3)
    asked()
    turn(host, "u4", "do u4", "provider_failed")

    requests = asked()
    assert length(requests) == 2
    assert length(asked_for(requests, "u4")) == 2
    refute_received {:unpaired, _context}
  end

  # The long input is the last of the operator's in the range, so a cut would keep it and free
  # less than a summary may take.
  test "a cut that would not shrink the context is no change", context do
    {host, _pid} =
      host(context,
        window: 100_000,
        provider: {Summariser, report: self(), overflow: {:always, "r3"}, summary: "SUMMARY"}
      )

    # These search the history and find nothing: results too small to drop or trim.
    turn(host, "u1", "recall")
    turn(host, "u2", "recall " <> String.duplicate("please ", 6_000))
    asked()
    turn(host, "r3", "go on", "provider_failed", :runtime)

    assert [_only_once] = asked_for(asked(), "r3")
    assert of_kind(context, "compacted") == []
    refute_received {:summarised, _messages, _max_bytes}
  end

  test "a provider that summarises has its summary in the context", context do
    summary = "SUMMARY-FROM-THE-MODEL"

    {host, _pid} =
      host(context, provider: {Summariser, report: self(), window: @window, summary: summary})

    turns(host, 1..10, long())

    assert_received {:summarised, [_ | _], max_bytes}
    assert max_bytes > 0
    assert [_ | _] = cuts = cuts(context)
    assert Enum.all?(cuts, &match?(%{"by" => "model", "summary" => ^summary}, &1))

    last = asked() |> List.last()
    assert [%{"content" => ^summary}] = Enum.filter(last, &(&1["role"] == "summary"))
    refute_received {:overflowed, _size}
    refute_received {:unpaired, _context}
  end

  test "a summary that fails leaves a note of what was removed", context do
    {host, _pid} =
      host(context, provider: {Summariser, report: self(), window: @window, summary: :error})

    turns(host, 1..10, long())

    assert_received {:summarised, [_ | _], _max_bytes}
    assert [_ | _] = cuts = cuts(context)
    assert Enum.all?(cuts, &(&1["by"] == "fallback"))

    last = asked() |> List.last()
    assert [%{"content" => note}] = Enum.filter(last, &(&1["role"] == "summary"))
    assert note =~ "history_search"
    refute_received {:overflowed, _size}
    refute_received {:unpaired, _context}
  end

  test "a restart builds the same compacted context from the journal", context do
    {host, pid} = host(context)
    turns(host, 1..10, long())
    assert cuts(context) != []
    live = asked() |> List.last()
    {:ok, state} = Host.status(host, @session)
    held = Projection.context(state)
    stop(pid)

    # A window that nothing here comes near, so that the next request compacts nothing more.
    {host, _pid} = host(context, window: 100_000, provider: {Provider, report: self()})
    {:ok, state} = Host.status(host, @session)
    assert Projection.context(state) == held

    turns(host, 11..11)
    [first | _rest] = asked()

    # What the last request held, the reply to it and the new input.
    assert Enum.take(first, length(live)) == live
    assert [%{"role" => "assistant"}, %{"id" => "u11"}] = Enum.drop(first, length(live))
    assert of_kind(context, "notice") == []
    refute_received {:unpaired, _context}
  end
end
