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
  def run(call, _emit, opts) do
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

      _run ->
        {:ok, "written"}
    end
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
  def approve?(_call, answer), do: answer
end

defmodule Wanda.SessionTest do
  @moduledoc """
  Whole turns through the host and the real core, and what is left of them when the core or the
  session is killed (SPEC sections 8.1 and 8.2).
  """
  use ExUnit.Case, async: true

  alias Wanda.{Core, Host, Journal}
  alias Wanda.SessionTest.{Approve, Executor, Provider, Rewrite}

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

    assert [%{"content" => "do u1"}, _reply, %{"content" => "written"}, _answer] =
             Wanda.Projection.context(state)

    # The session comes to rest just after its turn has ended.
    eventually(fn -> of_kind(context, "rest") != [] end)

    assert Enum.map(entries(context), & &1["kind"]) ==
             ~w(accepted busy turn_started input assistant started outcome result assistant
                turn_ended rest)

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
      # A whole turn makes eleven commits.
      for number <- 1..11 do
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
    assert Enum.map(first, & &1["id"]) == ["u1", "s1"]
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

  test "a session that keeps dying at rest is given up in its journal", context do
    {host, pid} = host(context, max_failures: 0)
    :ok = input(host, "u1")
    eventually(fn -> of_kind(context, "rest") != [] end)
    [{warden, _value}] = Registry.lookup(Module.concat(host, Registry), @session)

    for _death <- 1..2 do
      session =
        eventually(fn ->
          case GenServer.call(warden, :session) do
            {:ok, session} -> Process.alive?(session) && session
            _not_running -> false
          end
        end)

      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^session, _reason}
    end

    eventually(fn -> of_kind(context, "gave_up") != [] end)
    assert input(host, "u2") == {:error, :gave_up}
    stop(pid)

    {host, _pid} = host(context)
    assert input(host, "u2") == {:error, :gave_up}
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
    Process.sleep(100)
    assert {:ok, %{turn: nil, queue: [%{"id" => "u2"}]}} = Host.status(host, @session)

    :ok = Host.resume(host, @session)
    settled(host)
    assert length(runs(context)) == 2
    assert_sound(context)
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
