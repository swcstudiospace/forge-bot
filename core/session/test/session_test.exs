# Origin: wanda
defmodule Wanda.SessionTest.Provider do
  @moduledoc """
  A model that reads the context and nothing else: it asks for one call to `tool` after each
  input, and says `done` once a result has come back.
  """
  @behaviour Wanda.Provider

  @impl true
  def reply(context, _nudge, emit, opts) do
    if test = opts[:report], do: send(test, {:asked, self(), context})
    if opts[:block], do: receive(do: (:go -> :ok))
    emit.("delta")

    case Enum.reverse(context) do
      [%{"role" => "user"} | _earlier] ->
        args = Keyword.get(opts, :args, %{"path" => "a"})
        asked = [%{name: opts[:tool] || "write", args: args}]
        {:ok, %{stop: "tool_use", calls: Keyword.get(opts, :calls, asked)}}

      _answered ->
        {:ok, %{stop: "end", text: "done"}}
    end
  end
end

defmodule Wanda.SessionTest.Executor do
  @moduledoc "Records each call that runs, and does with it what the test asked for."
  @behaviour Wanda.Executor

  @impl true
  def run(call, emit, opts) do
    Agent.update(opts[:runs], &[call | &1])

    # What the journal held when the call started.
    if dir = opts[:journal] do
      {:ok, commits} = Wanda.Journal.read(dir)
      send(opts[:report], {:held, Enum.flat_map(commits, & &1.entries)})
    end

    case opts[:mode] do
      :block ->
        send(opts[:report], {:running, self(), call})
        Process.sleep(:infinity)

      :wait ->
        send(opts[:report], {:running, self(), call})
        id = call.id
        receive do: ({:wanda_interrupt, ^id} -> {:ok, "interrupted"})

      :big ->
        {:ok, String.duplicate("x", 20_000)}

      :answer ->
        send(opts[:report], {:running, self(), call})
        receive do: (:answer -> {:ok, "written"})

      :atoms ->
        {:ok, %{written: 1}}

      :crash ->
        raise "the executor broke"

      :emit ->
        send(opts[:report], {:running, self(), call})
        receive do: (:go -> :ok)
        emit.("chunk")
        send(opts[:report], :emitted)
        {:ok, "written"}

      _run ->
        {:ok, "written"}
    end
  end
end

defmodule Wanda.SessionTest.SlowContext do
  @moduledoc "An executor whose `context/3` waits for the test."
  @behaviour Wanda.Executor

  @impl true
  def context(_call, _messages, test) do
    send(test, {:context, self()})
    receive do: (:go -> :seen)
  end

  @impl true
  def run(call, _emit, _opts), do: {:ok, Atom.to_string(call.context)}
end

defmodule Wanda.SessionTest.BrokenContext do
  @moduledoc "An executor whose `context/3` raises."
  @behaviour Wanda.Executor

  @impl true
  def context(_call, _messages, _opts), do: raise("the context broke")

  @impl true
  def run(_call, _emit, test) do
    send(test, :ran)
    {:ok, "written"}
  end
end

defmodule Wanda.SessionTest.Questioner do
  @moduledoc false
  @behaviour Wanda.Questioner

  @impl true
  def ask(_question, :crash), do: raise("the questioner broke")

  def ask(_question, {:wait, test}) do
    send(test, :question)
    Process.sleep(:infinity)
  end
end

defmodule Wanda.SessionTest.Rewrite do
  @moduledoc false
  @behaviour Wanda.Hooks

  @impl true
  def invoke(:before_tool, %{args: args}, _opts), do: {:cont, Map.put(args, "path", "b")}
end

defmodule Wanda.SessionTest.Approve do
  @moduledoc false
  @behaviour Wanda.Approver

  @impl true
  def approve?(_call, {:wait, test}) do
    send(test, :approval)
    Process.sleep(:infinity)
  end

  def approve?(_call, answer), do: answer
end

defmodule Wanda.SessionTest do
  @moduledoc """
  Whole turns through the host and the real core, and what is left of them when the core or the
  session is killed (SPEC sections 8.1 and 8.2).
  """
  use ExUnit.Case, async: true

  alias Wanda.{Clarify, Core, Host, Journal, Lease}

  alias Wanda.SessionTest.{
    Approve,
    BrokenContext,
    Executor,
    Provider,
    Questioner,
    Rewrite,
    SlowContext
  }

  @moduletag timeout: 280_000
  # The reports of the processes that the tests kill are shown only when a test fails.
  @moduletag :capture_log
  @session "s1"

  setup do
    root =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "session-#{System.unique_integer([:positive])}"
      )

    {:ok, runs} = Agent.start_link(fn -> [] end)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, runs: runs}
  end

  defp tools(overrides \\ %{}) do
    [
      Map.merge(%{"name" => "write", "class" => "write", "decision" => "allow"}, overrides),
      %{"name" => "wait", "class" => "read", "decision" => "allow", "interruptible" => true}
    ]
  end

  defp host(context, opts \\ []) do
    name = :"host#{System.unique_integer([:positive])}"

    defaults = [
      name: name,
      root: context.root,
      core: Core.command(Path.expand("core/main/wanda_core")),
      tools: tools(),
      provider: {Provider, []},
      executor: {Executor, runs: context.runs},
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

  test "a warden busy loading its session is waited for, not given up on", context do
    {host, _pid} = host(context)
    assert input(host, "a") == :ok
    [{warden, _value}] = Registry.lookup(Module.concat(host, Registry), @session)
    # As a warden stands while Session.start_link reads a long journal.
    :ok = :sys.suspend(warden)
    waiting = Task.async(fn -> input(host, "b") end)
    # The call has reached the warden, so the pause below is spent waiting on it.
    eventually(fn -> Process.info(warden, :message_queue_len) != {:message_queue_len, 0} end)
    Process.sleep(6_000)
    :ok = :sys.resume(warden)
    assert Task.await(waiting, 30_000) == :ok
  end

  test "a revive whose warden dies with it in hand says so", context do
    {host, _pid} = host(context)
    assert input(host, "a") == :ok
    [{warden, _value}] = Registry.lookup(Module.concat(host, Registry), @session)
    :ok = :sys.suspend(warden)
    reviving = Task.async(fn -> Host.revive(host, @session) end)
    eventually(fn -> Process.info(warden, :message_queue_len) != {:message_queue_len, 0} end)
    Process.exit(warden, :kill)
    assert Task.await(reviving) == {:error, :interrupted}
  end

  defp input(host, id, lane \\ :steering),
    do: Host.input(host, @session, %{id: id, lane: lane, source: :operator, content: "do #{id}"})

  defp entries(context) do
    {:ok, commits} = Journal.read(Path.join(context.root, @session))
    Enum.flat_map(commits, & &1.entries)
  end

  defp of_kind(context, kind), do: Enum.filter(entries(context), &(&1["kind"] == kind))

  defp runs(context), do: context.runs |> Agent.get(& &1) |> Enum.reverse()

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

  # Over: the input was admitted, nothing is queued and no turn is open.
  defp settled(host) do
    eventually(fn ->
      {:ok, state} = Host.status(host, @session)
      if state.turn == nil and state.queue == [] and state.last_end, do: state
    end)
  end

  # What must hold of any journal, however its writers died.
  defp assert_sound(context) do
    entries = entries(context)
    admitted = for %{"kind" => "input", "id" => id} <- entries, do: id
    assert admitted == Enum.uniq(admitted), "an input was admitted twice"

    calls =
      for %{"kind" => "assistant", "calls" => calls} <- entries, %{"id" => id} <- calls, do: id

    results = for %{"kind" => "result", "id" => id} <- entries, do: id
    assert results == calls, "not exactly one result for each call, in order"

    ran = Enum.map(runs(context), & &1.id)
    assert ran == Enum.uniq(ran), "a call ran twice"

    started = for %{"kind" => "started", "id" => id} <- entries, do: id
    assert Enum.all?(ran, &(&1 in started)), "a call ran before its start was durable"
  end

  test "a turn goes from an input to an answer, and every step is journalled", context do
    opts = [runs: context.runs, journal: Path.join(context.root, @session), report: self()]
    {host, _pid} = host(context, executor: {Executor, opts})
    :ok = Host.subscribe(host, @session)

    assert input(host, "u1") == :ok
    assert_receive {:wanda, @session, {:delta, "delta"}}, 30_000
    assert_receive {:wanda, @session, {:turn_ended, "text_response"}}, 30_000
    settled(host)

    # The reply's row and the call's start were durable before the call ran (SPEC 5.2 (5)).
    assert_receive {:held, held}, 30_000
    assert Enum.map(held, & &1["kind"]) |> Enum.take(-2) == ["assistant", "started"]

    assert [%{args: %{"path" => "a"}}] = runs(context)
    assert [%{"status" => "ok"}] = of_kind(context, "result")
    assert [%{"content" => "written"}] = of_kind(context, "outcome")
    {:ok, state} = Host.status(host, @session)

    assert [
             %{"role" => "system"},
             %{"content" => "do u1"},
             _reply,
             %{"content" => "written"},
             _answer
           ] = Wanda.Projection.context(state)

    # The session comes to rest just after its turn has ended.
    eventually(fn -> of_kind(context, "rest") != [] end)

    assert Enum.map(entries(context), & &1["kind"]) ==
             ~w(accepted busy turn_started prefix input model_request assistant started outcome
                result model_request assistant turn_ended rest)

    assert_sound(context)
  end

  # Kills the core or the session just before or just after the commit of that number.
  defp killer(target, stage, number, commits) do
    fn
      ^stage, _entries, state ->
        :counters.add(commits, 1, 1)
        if :counters.get(commits, 1) == number, do: kill(target, state)

      _other, _entries, _state ->
        :ok
    end
  end

  defp kill(:session, _state), do: Process.exit(self(), :kill)
  defp kill(:core, %{core: nil}), do: :ok

  defp kill(:core, %{core: core}) do
    {:os_pid, os_pid} = Port.info(core.port, :os_pid)
    {_output, 0} = System.cmd("kill", ["-9", "#{os_pid}"])
    :ok
  end

  # A caller whose request was cut looks before it sends again.
  defp deliver(context, host, id) do
    case input(host, id) do
      :ok ->
        :ok

      {:error, :interrupted} ->
        Process.sleep(20)

        unless Enum.any?(of_kind(context, "accepted"), &(&1["id"] == id)),
          do: deliver(context, host, id)
    end
  end

  for target <- [:core, :session], stage <- [:before_commit, :after_commit] do
    test "killing the #{target} #{stage} of any commit loses no input and runs no call twice",
         context do
      # A whole turn makes thirteen commits.
      for number <- 1..13 do
        root = Path.join(context.root, "#{number}")
        {:ok, runs} = Agent.start_link(fn -> [] end)
        context = %{context | root: root, runs: runs}
        commits = :counters.new(1, [:atomics])
        {host, pid} = host(context, tap: killer(unquote(target), unquote(stage), number, commits))

        deliver(context, host, "u1")
        state = settled(host)

        # The last commit follows the end of the turn: without it, nothing was killed.
        eventually(fn -> :counters.get(commits, 1) >= number end)
        assert state.last_end == "text_response", "kill at commit #{number}: #{state.last_end}"
        assert [%{"id" => "u1"}] = of_kind(context, "input"), "kill at commit #{number}"
        assert_sound(context)
        stop(pid)
      end
    end
  end

  test "a call cut while it ran is reported unknown and never run again", context do
    {host, _pid} =
      host(context, executor: {Executor, runs: context.runs, mode: :block, report: self()})

    :ok = input(host, "u1")
    assert_receive {:running, task, _call}, 30_000
    {:links, [session | _]} = Process.info(task, :links)
    Process.exit(session, :kill)

    settled(host)
    assert [%{"status" => "unknown"}] = of_kind(context, "result")
    assert length(runs(context)) == 1
    assert_sound(context)
  end

  test "queued steering and follow-ups are delivered after a restart", context do
    {host, pid} = host(context, provider: {Provider, report: self(), block: true})

    :ok = input(host, "u1")
    assert_receive {:asked, _task, _context}, 30_000
    :ok = input(host, "f1", :follow_up)
    :ok = input(host, "s1", :steering)
    stop(pid)

    {host, _pid} = host(context, provider: {Provider, report: self()})

    assert_receive {:asked, _task, first}, 30_000
    assert [%{"role" => "system"} | messages] = first
    assert Enum.map(messages, & &1["id"]) == ["u1", "s1"]
    settled(host)

    assert Enum.map(of_kind(context, "input"), & &1["id"]) == ["u1", "s1", "f1"]
    assert_sound(context)
  end

  test "a session that keeps crashing is given up, and stays down after a restart", context do
    crashing = :counters.new(1, [:atomics])
    :counters.add(crashing, 1, 1)

    tap = fn
      :after_commit, [%{"kind" => "busy"}], _state ->
        if :counters.get(crashing, 1) == 1, do: Process.exit(self(), :kill)

      _stage, _entries, _state ->
        :ok
    end

    {host, pid} = host(context, tap: tap)
    assert input(host, "u1") in [:ok, {:error, :interrupted}]

    eventually(fn -> of_kind(context, "gave_up") != [] end)
    assert length(of_kind(context, "busy")) == 6
    assert input(host, "u2") == {:error, :gave_up}
    stop(pid)

    {host, _pid} = host(context)
    Process.sleep(200)
    assert input(host, "u2") == {:error, :gave_up}
    assert length(of_kind(context, "busy")) == 6

    assert Host.revive(host, @session) == :ok
    settled(host)
    assert Enum.map(of_kind(context, "input"), & &1["id"]) == ["u1"]
    assert_sound(context)
  end

  test "a cancel stops what runs and holds the queue until the next input", context do
    {host, _pid} =
      host(context, executor: {Executor, runs: context.runs, mode: :block, report: self()})

    :ok = input(host, "u1")
    assert_receive {:running, task, _call}, 30_000
    monitor = Process.monitor(task)
    :ok = input(host, "f1", :follow_up)
    assert Host.cancel(host, @session) == :ok
    assert_receive {:DOWN, ^monitor, :process, ^task, _reason}, 30_000

    assert [%{"status" => "may_have_had_effects"}] = of_kind(context, "result")
    assert [%{"reason" => "interrupted"}] = of_kind(context, "turn_ended")
    assert {:ok, %{held: true, queue: [%{"id" => "f1"}]}} = Host.status(host, @session)
  end

  test "steering ends a wait that can be ended", context do
    {host, _pid} =
      host(context,
        provider: {Provider, tool: "wait"},
        executor: {Executor, runs: context.runs, mode: :wait, report: self()}
      )

    :ok = input(host, "u1")
    assert_receive {:running, _task, _call}, 30_000
    :ok = input(host, "s1", :steering)

    assert_receive {:running, task, call}, 30_000
    send(task, {:wanda_interrupt, call.id})
    settled(host)

    assert [%{"content" => "interrupted"} | _] = of_kind(context, "outcome")
    assert_sound(context)
  end

  test "a suspended session queues and does not run", context do
    {host, _pid} = host(context)
    assert Host.suspend(host, @session) == {:error, :unknown_session}
    :ok = input(host, "u1")
    settled(host)

    :ok = Host.suspend(host, @session)
    :ok = input(host, "u2")
    # A later input with a queued id takes its place.
    other = %{id: "u2", lane: :steering, source: :operator, content: "other"}
    assert Host.input(host, @session, other) == :ok
    Process.sleep(100)

    assert {:ok, %{turn: nil, queue: [%{"id" => "u2", "content" => "other"}]}} =
             Host.status(host, @session)

    :ok = Host.resume(host, @session)
    settled(host)
    assert length(runs(context)) == 2
    assert_sound(context)
  end

  test "a retry of an input that the open turn took before a crash is dropped", context do
    dir = Path.join(context.root, @session)
    File.mkdir_p!(dir)
    {:ok, lease} = Lease.acquire(dir)
    {:ok, journal, _commits} = Journal.open(dir, lease)
    row = %{"id" => "u1", "lane" => "steering", "source" => "operator"}

    entries = [
      Map.merge(row, %{"kind" => "accepted", "content" => "do u1"}),
      %{"kind" => "turn_started", "run_id" => "s1.1"},
      Map.put(row, "kind", "input")
    ]

    {:ok, journal, _commit} = Journal.commit(journal, entries)
    Journal.close(journal)
    Lease.release(lease)

    {host, _pid} = host(context, provider: {Provider, block: true})
    assert input(host, "u1") == :ok
    assert length(of_kind(context, "accepted")) == 1
  end

  test "a hook's rewrite is what is journalled and run", context do
    {host, _pid} = host(context, hooks: {Rewrite, nil}, hook_points: ["before_tool"])
    :ok = input(host, "u1")
    settled(host)

    assert [%{args: %{"path" => "b"}}] = runs(context)
    assert [%{"calls" => [%{"args" => %{"path" => "b"}}]} | _] = of_kind(context, "assistant")
  end

  test "a call that needs approval runs only when it is given", context do
    for {answer, status, count} <- [{false, "not_executed", 0}, {true, "ok", 1}] do
      root = Path.join(context.root, "#{answer}")
      {:ok, runs} = Agent.start_link(fn -> [] end)
      context = %{context | root: root, runs: runs}

      {host, pid} =
        host(context, tools: tools(%{"decision" => "ask"}), approver: {Approve, answer})

      :ok = input(host, "u1")
      settled(host)

      assert [%{"status" => ^status}] = of_kind(context, "result")
      assert length(runs(context)) == count
      stop(pid)
    end
  end

  test "an approval that was open when the session stopped is asked for again", context do
    ask = tools(%{"decision" => "ask"})
    {host, pid} = host(context, tools: ask, approver: {Approve, {:wait, self()}})

    :ok = input(host, "u1")
    assert_receive :approval, 30_000
    stop(pid)
    assert runs(context) == []

    {host, _pid} = host(context, tools: ask, approver: {Approve, true})
    settled(host)

    assert [%{"status" => "ok"}] = of_kind(context, "result")
    assert length(of_kind(context, "approval_requested")) == 2
    assert_sound(context)
  end

  test "a held call is taken up whatever the size of its arguments", context do
    ask = tools(%{"decision" => "ask"})

    # The last batch fits beside the held call, or is left out.
    for size <- [300_000, 500_000] do
      context = %{context | root: Path.join(context.root, "#{size}")}
      args = %{"path" => String.duplicate("a", size)}
      opts = [tools: ask, provider: {Provider, args: args}]
      {host, pid} = host(context, opts ++ [approver: {Approve, {:wait, self()}}])

      :ok = input(host, "u1")
      assert_receive :approval, 30_000
      stop(pid)

      {host, pid} = host(context, opts ++ [approver: {Approve, true}])
      assert settled(host).last_end == "text_response"
      assert [%{"status" => "ok"}] = of_kind(context, "result")
      assert length(of_kind(context, "busy")) == 2
      stop(pid)
    end
  end

  test "a turn that is taken up at its limit of model calls makes no more", context do
    opts = [max_model_calls: 1, provider: {Provider, report: self(), block: true}]
    {host, pid} = host(context, opts)

    :ok = input(host, "u1")
    assert_receive {:asked, _task, _context}, 30_000
    stop(pid)

    {host, _pid} = host(context, opts)
    state = settled(host)

    assert state.last_end == "iteration_limit"
    assert state.held
    refute_received {:asked, _task, _context}
  end

  test "a tool that ended the turn still ends it when the session dies before the row", context do
    tap = fn
      :after_commit, [%{"kind" => "outcome"}], _state -> Process.exit(self(), :kill)
      _stage, _entries, _state -> :ok
    end

    {host, _pid} =
      host(context,
        tools: tools(%{"ends_turn" => true}),
        provider: {Provider, report: self()},
        tap: tap
      )

    assert input(host, "u1") == :ok
    assert settled(host).last_end == "text_response"
    assert [%{"status" => "ok"}] = of_kind(context, "result")
    assert_received {:asked, _task, _context}
    refute_received {:asked, _task, _context}
    assert_sound(context)
  end

  test "a cancel keeps what a call had already answered", context do
    {host, _pid} =
      host(context, executor: {Executor, runs: context.runs, mode: :answer, report: self()})

    :ok = input(host, "u1")
    assert_receive {:running, task, _call}, 30_000
    {:links, [session | _]} = Process.info(task, :links)

    # The cancel is in the mailbox ahead of the answer.
    :ok = :sys.suspend(session)
    cancel = Task.async(fn -> Host.cancel(host, @session) end)
    eventually(fn -> Process.info(session, :message_queue_len) != {:message_queue_len, 0} end)
    monitor = Process.monitor(task)
    send(task, :answer)
    assert_receive {:DOWN, ^monitor, :process, ^task, _reason}, 30_000
    :ok = :sys.resume(session)
    assert Task.await(cancel) == :ok

    assert [%{"ok" => true, "content" => "written"}] = of_kind(context, "outcome")
    assert [%{"status" => "may_have_had_effects"}] = of_kind(context, "result")
  end

  test "a turn is taken up with arguments nested as deep as a reply may have them", context do
    deep = Enum.reduce(1..59, %{"path" => "a"}, fn _level, inner -> %{"in" => inner} end)
    killed = :counters.new(1, [:atomics])

    tap = fn
      :after_commit, [%{"kind" => "result"}], _state ->
        :counters.add(killed, 1, 1)
        if :counters.get(killed, 1) == 1, do: Process.exit(self(), :kill)

      _stage, _entries, _state ->
        :ok
    end

    {host, _pid} = host(context, provider: {Provider, args: deep}, tap: tap)
    assert input(host, "u1") == :ok

    assert settled(host).last_end == "text_response"
    assert [%{args: ^deep}] = runs(context)
    assert length(of_kind(context, "busy")) == 2
    assert_sound(context)
  end

  test "a live session reads content as a restarted one would", context do
    {host, _pid} =
      host(context,
        provider: {Provider, report: self()},
        executor: {Executor, runs: context.runs, mode: :atoms}
      )

    content = %{do: :it}
    given = %{id: "u1", lane: :steering, source: :operator, content: content}
    assert Host.input(host, @session, given) == :ok
    assert_receive {:asked, _task, first}, 30_000
    assert %{"content" => %{"do" => "it"}} = List.last(first)
    assert_receive {:asked, _task, second}, 30_000
    assert %{"content" => %{"written" => 1}} = List.last(second)
    settled(host)
  end

  test "a session keeps no more than its journal may hold", context do
    {host, _pid} =
      host(context,
        max_journal_bytes: 8_000,
        executor: {Executor, runs: context.runs, mode: :big}
      )

    :ok = input(host, "u1")
    settled(host)

    assert [%{"ok" => false, "content" => "the content of the call could not be kept"}] =
             of_kind(context, "outcome")

    large = %{id: "u2", lane: :steering, source: :operator, content: String.duplicate("y", 9_000)}
    assert Host.input(host, @session, large) == {:error, :journal_full}
    assert length(of_kind(context, "accepted")) == 1
  end

  test "a journal that is no session's does not keep the others from recovering", context do
    {host, pid} = host(context, provider: {Provider, report: self(), block: true})
    :ok = input(host, "u1")
    assert_receive {:asked, _task, _context}, 30_000
    stop(pid)

    # Whole frames, holding a call that no turn ever asked for. It sorts before the other.
    dir = Path.join(context.root, "a0")
    {:ok, lease} = Wanda.Lease.acquire(dir)
    {:ok, journal, []} = Journal.open(dir, lease)
    {:ok, journal, _commit} = Journal.commit(journal, [%{"kind" => "started", "id" => "x"}])
    Journal.close(journal)
    Wanda.Lease.release(lease)

    {host, _pid} = host(context)
    settled(host)
    assert_sound(context)

    # Asked for by name, it is refused and not restarted.
    good = %{id: "u1", lane: :steering, source: :operator, content: "hi"}
    assert Host.input(host, "a0", good) == {:error, :corrupt}
    assert Host.status(host, "a0") == {:error, :corrupt}
  end

  test "a malformed reply ends the turn and not the session", context do
    {host, _pid} = host(context, provider: {Provider, calls: nil})
    :ok = input(host, "u1")

    eventually(fn ->
      match?([%{"reason" => "provider_failed"}], of_kind(context, "turn_ended"))
    end)

    assert length(of_kind(context, "busy")) == 1
  end

  test "a reply that the core cannot read ends the turn and not the session", context do
    deep = Enum.reduce(1..80, "x", fn _level, inner -> %{"a" => inner} end)
    {host, _pid} = host(context, provider: {Provider, args: deep})

    :ok = input(host, "u1")

    eventually(fn ->
      match?([%{"reason" => "provider_failed"}], of_kind(context, "turn_ended"))
    end)

    assert of_kind(context, "assistant") == []
    assert runs(context) == []
  end

  test "arguments that are not an object settle their own call", context do
    {host, _pid} = host(context, provider: {Provider, args: ["a"]})

    :ok = input(host, "u1")
    settled(host)

    assert [%{"status" => "not_executed", "why" => "bad_arguments"}] = of_kind(context, "result")
    assert runs(context) == []
  end

  test "a session whose lease another holds is down until it is revived", context do
    {:ok, lease} = Wanda.Lease.acquire(Path.join(context.root, @session))
    {host, _pid} = host(context)

    assert input(host, "u1") == {:error, :locked}
    assert Host.revive(host, @session) == {:error, :locked}

    Wanda.Lease.release(lease)
    assert Host.revive(host, @session) == :ok
    assert input(host, "u1") == :ok
    settled(host)
    assert_sound(context)
  end

  test "a retry of an input that a turn took is not delivered again", context do
    {host, _pid} = host(context)
    :ok = input(host, "u1")
    settled(host)

    assert input(host, "u1") == :ok
    Process.sleep(100)
    settled(host)
    assert length(of_kind(context, "accepted")) == 1
    assert length(runs(context)) == 1
  end

  test "revive makes no session, and a suspend or resume that changes nothing writes nothing",
       context do
    {host, _pid} = host(context)
    assert Host.revive(host, "nobody") == {:error, :unknown_session}
    refute File.exists?(Path.join(context.root, "nobody"))

    :ok = input(host, "u1")
    settled(host)
    :ok = Host.resume(host, @session)
    :ok = Host.suspend(host, @session)
    :ok = Host.suspend(host, @session)
    assert of_kind(context, "resumed") == []
    assert length(of_kind(context, "suspended")) == 1
  end

  test "a model that never answers is given up on", context do
    {host, _pid} =
      host(context, provider: {Provider, block: true}, timeouts: %{model: 100})

    :ok = input(host, "u1")

    eventually(fn ->
      match?([%{"reason" => "provider_failed"}], of_kind(context, "turn_ended"))
    end)
  end

  test "a call that never returns is killed and may have had effects", context do
    {host, _pid} =
      host(context,
        executor: {Executor, runs: context.runs, mode: :block, report: self()},
        timeouts: %{tool: 200}
      )

    :ok = input(host, "u1")
    assert_receive {:running, task, _call}, 30_000
    monitor = Process.monitor(task)
    assert_receive {:DOWN, ^monitor, :process, ^task, _reason}, 30_000
    settled(host)

    assert [%{"ok" => false, "content" => content}] = of_kind(context, "outcome")
    assert content == "the call did not finish in time, and may have had effects"
    assert_sound(context)
  end

  test "an approval that is never answered is a refusal", context do
    {host, _pid} =
      host(context,
        tools: tools(%{"decision" => "ask"}),
        approver: {Approve, {:wait, self()}},
        timeouts: %{approval: 100}
      )

    :ok = input(host, "u1")
    settled(host)

    assert [%{"status" => "not_executed"}] = of_kind(context, "result")
    assert runs(context) == []
  end

  test "plan mode refuses an approval that is open", context do
    {host, _pid} =
      host(context, tools: tools(%{"decision" => "ask"}), approver: {Approve, {:wait, self()}})

    :ok = input(host, "u1")
    assert_receive :approval, 30_000
    :ok = Host.mode(host, @session, :plan)
    settled(host)

    assert [%{"status" => "not_executed"}] = of_kind(context, "result")
    assert runs(context) == []
  end

  test "only a tool that may write is said to have had effects when it crashes", context do
    for {tool, content} <- [
          {"write", "the executor failed, and the call may have had effects"},
          {"wait", "the tool failed"}
        ] do
      root = Path.join(context.root, tool)
      {:ok, runs} = Agent.start_link(fn -> [] end)
      context = %{context | root: root, runs: runs}

      {host, pid} =
        host(context,
          provider: {Provider, tool: tool},
          executor: {Executor, runs: runs, mode: :crash}
        )

      :ok = input(host, "u1")
      settled(host)
      assert [%{"ok" => false, "content" => ^content}] = of_kind(context, "outcome")
      stop(pid)
    end
  end

  defp clarifying(context, questioner) do
    host(context,
      tools: [Clarify.declaration()],
      provider: {Provider, calls: [%{name: "clarify", args: %{"question" => "which?"}}]},
      questioner: {Questioner, questioner}
    )
  end

  test "a questioner that crashes is not reported as the executor", context do
    {host, _pid} = clarifying(context, :crash)
    :ok = input(host, "u1")
    settled(host)

    assert [%{"ok" => false, "content" => "the question could not be put to the operator"}] =
             of_kind(context, "outcome")
  end

  test "a new message sets an open question aside", context do
    {host, _pid} = clarifying(context, {:wait, self()})
    :ok = input(host, "u1")
    assert_receive :question, 30_000
    :ok = input(host, "s1", :steering)

    eventually(fn ->
      match?(
        [%{"content" => "set aside: a new message arrived before an answer"} | _],
        of_kind(context, "outcome")
      )
    end)
  end

  test "a task that emits output waits for the session to take it", context do
    {host, _pid} =
      host(context, executor: {Executor, runs: context.runs, mode: :emit, report: self()})

    :ok = Host.subscribe(host, @session)
    :ok = input(host, "u1")
    assert_receive {:running, task, _call}, 30_000
    {:links, [session | _]} = Process.info(task, :links)

    :sys.suspend(session)
    send(task, :go)
    refute_receive :emitted, 200
    :sys.resume(session)

    assert_receive :emitted, 30_000
    assert_receive {:wanda, @session, {:output, _id, "chunk"}}, 30_000
    settled(host)
  end

  test "a slow context does not block the session", context do
    {host, _pid} = host(context, executor: {SlowContext, self()})
    :ok = input(host, "u1")
    assert_receive {:context, task}, 30_000

    assert Host.suspend(host, @session) == :ok
    send(task, :go)

    eventually(fn ->
      match?([%{"content" => "seen"}], of_kind(context, "outcome"))
    end)
  end

  test "a call whose context cannot be built did not run", context do
    {host, _pid} = host(context, executor: {BrokenContext, self()})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = input(host, "u1")
        settled(host)
      end)

    assert log =~ "the context of a call failed: RuntimeError"

    content = "the context of the call could not be built, so it did not run"
    assert [%{"ok" => false, "content" => ^content}] = of_kind(context, "outcome")
    refute_received :ran
  end

  test "a core that cannot be started ends the turn and gives nothing up", context do
    File.mkdir_p!(context.root)
    core = Path.join(context.root, "not-a-program")
    File.write!(core, "")
    File.chmod!(core, 0o755)
    {host, _pid} = host(context, core: {core, []})
    # It can no longer be run, after the host has started with it.
    File.chmod!(core, 0o644)

    :ok = input(host, "u1")

    eventually(fn ->
      match?([%{"reason" => "incomplete_response"}], of_kind(context, "turn_ended"))
    end)

    assert length(of_kind(context, "busy")) == 1
    assert {:ok, %{gave_up: false, queue: [%{"id" => "u1"}]}} = Host.status(host, @session)
  end

  test "options that no session could run with are refused at start", context do
    tree = Path.join(context.root, "tree")
    File.mkdir_p!(tree)
    File.ln_s!(tree, Path.join(context.root, "link"))
    guest = {Wanda.Executor.Guest, guest: :none}
    inside = {Wanda.Policy.JsonFile, Path.join(context.root, "link/policy.json")}

    # Kernel path is tree/policy.json (link -> tree/sub, then ".."), though the
    # lexical path x/policy.json looks outside the tree.
    File.mkdir_p!(Path.join(tree, "sub"))
    File.mkdir_p!(Path.join(context.root, "x"))
    File.ln_s!(Path.join(tree, "sub"), Path.join(context.root, "x/link"))
    via_dotdot = {Wanda.Policy.JsonFile, Path.join(context.root, "x/link/../policy.json")}
    # Same, through a relative symlink target containing "..".
    File.ln_s!("../tree/sub", Path.join(context.root, "x/link_rel"))
    via_rel_dotdot = {Wanda.Policy.JsonFile, Path.join(context.root, "x/link_rel/../policy.json")}
    # A link inside the tree leads out again, so the tools could point it elsewhere.
    File.mkdir_p!(Path.join(context.root, "safe"))
    File.ln_s!(Path.join(context.root, "safe"), Path.join(tree, "out"))
    File.ln_s!(Path.join(tree, "out"), Path.join(context.root, "via"))
    through_tree = {Wanda.Policy.JsonFile, Path.join(context.root, "via/policy.json")}

    # A directory in the tree that `..` leads out of: the tools could put a link in its place.
    via_tree_dir = {Wanda.Policy.JsonFile, Path.join(tree, "sub/../../policy.json")}

    File.write!(Path.join(tree, "core"), "")
    File.chmod!(Path.join(tree, "core"), 0o755)
    not_runnable = Path.join(context.root, "not-runnable")
    File.write!(not_runnable, "")
    core_inside = {Path.join(context.root, "link/core"), []}
    # As under QEMU, where the core is an argument.
    core_argument = {Path.expand("core/main/wanda_core"), [Path.join(tree, "core")]}
    qemu = Path.join(context.root, "qemu-x86_64")
    File.write!(qemu, "")
    File.chmod!(qemu, 0o755)
    no_core_behind = {qemu, ["-cpu", "max", "/nonexistent/wanda_core"]}
    core_behind_not_runnable = {qemu, ["-cpu", "max", not_runnable]}
    loop = Path.join(context.root, "loop")
    File.ln_s!(loop, loop)
    looped = {Wanda.Policy.JsonFile, Path.join(loop, "policy.json")}

    assert %{restart: :temporary} = Wanda.Session.child_spec([])

    # One more than the core takes in a list.
    too_many = for n <- 1..257, do: %{"name" => "t#{n}", "class" => "read"}

    for {opts, message} <- [
          {[tools: too_many], ~r/at most 256/},
          {[tools: tools(%{"required" => List.duplicate("a", 257)})], ~r/not a tool/},
          {[max_failure: 1], ~r/unknown options/},
          {[core: {"/nonexistent/wanda_core", []}], ~r/no core/},
          {[core: {"/nonexistent/wanda_core", [:atom]}], ~r/core arguments/},
          {[core: {nil, []}], ~r/qemu/},
          {[core: no_core_behind], ~r/no core behind/},
          {[core: {not_runnable, []}], ~r/no core at .* that can be run/},
          {[core: core_behind_not_runnable], ~r/no core behind/},
          {[work_tree: :tree], ~r/work_tree must be a path/},
          {[tools: tools(%{"decision" => "alow"})], ~r/not a tool/},
          {[tools: [%{"name" => "x"}]], ~r/not a tool/},
          {[timeouts: %{models: 1}], ~r/not a timeout/},
          {[timeouts: %{model: 0}], ~r/not a timeout/},
          {[timeouts: %{model: "soon"}], ~r/not a timeout/},
          {[policy: inside, work_tree: tree], ~r/inside the work tree/},
          {[policy: via_dotdot, work_tree: tree], ~r/inside the work tree/},
          {[policy: via_rel_dotdot, work_tree: tree], ~r/inside the work tree/},
          {[policy: through_tree, work_tree: tree], ~r/inside the work tree/},
          {[policy: via_tree_dir, work_tree: tree], ~r/inside the work tree/},
          {[policy: inside, work_tree: nil], ~r/work_tree must be a path/},
          {[policy: inside, executor: guest], ~r/give work_tree/},
          {[core: core_inside, work_tree: tree], ~r/the core .* inside the work tree/},
          {[core: core_argument, work_tree: tree], ~r/the core .* inside the work tree/},
          {[policy: looped, work_tree: tree], ~r/too many links/},
          {[tools: tools() ++ [hd(tools())]], ~r/tools named twice: \["write"\]/}
        ] do
      assert_raise ArgumentError, message, fn -> host(context, opts) end
    end

    assert_raise ArgumentError, ~r/missing options/, fn ->
      Host.start_link(name: :incomplete, root: context.root)
    end

    # A tool carrying an extra metadata key is tolerated, as before.
    {extra_host, extra_pid} = host(context, tools: tools(%{"vendor" => "x"}))
    assert is_atom(extra_host)
    stop(extra_pid)

    # Atom keys nested in parameters encode through JSON, so they are accepted.
    atom_params = %{
      "required" => ["path"],
      "parameters" => %{
        type: "object",
        properties: %{path: %{"type" => "string"}},
        required: ["path"]
      }
    }

    {atom_host, atom_pid} = host(context, tools: tools(atom_params))
    assert is_atom(atom_host)
    stop(atom_pid)
  end

  test "what the host cannot take is refused before it is journalled", context do
    {host, _pid} = host(context)
    good = %{id: "u1", lane: :steering, source: :operator, content: "hi"}

    assert Host.input(host, "../elsewhere", good) == {:error, :invalid_session}
    assert Host.input(host, @session, %{good | id: "a\"b"}) == {:error, :invalid_id}
    # The core counts an id in bytes: these are 65 characters and 130 bytes.
    long = String.duplicate("é", 65)
    assert Host.input(host, @session, %{good | id: long}) == {:error, :invalid_id}
    assert Host.input(host, @session, %{good | lane: :urgent}) == {:error, :invalid_lane}
    assert Host.input(host, @session, %{good | lane: {:no, 1}}) == {:error, :invalid_lane}
    assert Host.input(host, @session, %{good | source: %{}}) == {:error, :invalid_source}
    assert Host.input(host, @session, %{good | source: :model}) == {:error, :invalid_source}
    assert Host.input(host, @session, %{good | content: {1, 2}}) == {:error, :invalid_content}
    refute File.exists?(Journal.path(Path.join(context.root, @session)))
  end
end
