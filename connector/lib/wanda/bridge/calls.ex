# Origin: wanda
defmodule Wanda.Bridge.Calls do
  @moduledoc """
  Takes the calls of a bridge to its Wanda sessions, one turn at a time, and gives each caller what
  its call came to.

  One call is in a session at a time, so that a result can only be its own. A call of a task runs in
  that task's own session, `task-<id>`, and only while the task is taken. Every other call runs in
  the bridge's session, which is left for a new one before its journal is full.

  A call with a `call_id` is run once. While it waits or runs, the same id with the same tool,
  arguments and task joins it, and once it is over, the id gives what the journal holds of it. Such
  a call is
  given to the host as input `c-<call_id>` with a digest of its arguments, so that the ids of the
  journals that are kept are known again after a restart. It goes on when its caller goes away,
  which ends a call without one.
  """

  use GenServer

  alias Wanda.Bridge.{Approvals, Tasks}
  alias Wanda.{Host, Journal, Projection}

  # Under what the session takes of one reply's arguments.
  @max_args_bytes 524_288
  # Each waiting call holds its arguments, so only so many may wait.
  @max_waiting 32
  @waits ~w(shell job_wait)
  # What the tools take when a call names no time.
  @default_ms %{"shell" => 120_000, "job_wait" => 60_000}
  # What is kept of a call's time for its answer, and the least that is worth beginning with.
  @margin_ms 10_000
  @least_ms 15_000
  # How many of the bridge's sessions' journals stay on disk.
  @kept 4
  # A session that cannot take anything more is left for a new one.
  @spent [:crashed, :gave_up, :corrupt, :locked, :journal_full]
  @call_id ~r/\A[A-Za-z0-9_-]{1,60}\z/
  @session ~r/\A(?:bridge-[1-9][0-9]{0,8}|task-[0-9a-f]{16})\z/

  defstruct [
    :host,
    :state,
    :access,
    :tools,
    :tasks,
    :approvals,
    :rotate_at_bytes,
    :call_timeout_ms,
    :max_wait_ms,
    # Where the executor reads when the running call's command must have ended.
    :ends,
    :boot,
    :number,
    :notice,
    :current,
    # The call ids that were given to a session: the tool, digest, task and session of each.
    remembered: %{},
    # The sessions that a restart cut in the middle of a turn.
    left: [],
    seq: 0,
    subscribed: MapSet.new(),
    queue: []
  ]

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc false
  def wanted?(calls, input), do: GenServer.call(calls, {:wanted?, input}, :infinity)

  @doc false
  def result(calls, input, message), do: GenServer.cast(calls, {:result, input, message})

  # A turn that a restart cut would ask again for an approval that it was waiting for, and run its
  # call for nobody. So those turns are ended once the host is there, as a child of the bridge.
  @doc false
  def end_left(calls), do: GenServer.call(calls, :end_left, :infinity)

  # The session of a task that was reported is stopped.
  @doc false
  def reported(calls, task), do: GenServer.call(calls, {:reported, task}, :infinity)

  @doc false
  def running_task(calls), do: GenServer.call(calls, :running_task, :infinity)

  @impl true
  def init(opts) do
    root = Keyword.fetch!(opts, :state)
    {remembered, left} = read_kept(root)

    {:ok,
     %__MODULE__{
       host: Keyword.fetch!(opts, :host),
       state: root,
       access: Keyword.fetch!(opts, :access),
       tools: MapSet.new(Keyword.fetch!(opts, :tools), & &1["name"]),
       tasks: Keyword.fetch!(opts, :tasks),
       approvals: Keyword.fetch!(opts, :approvals),
       rotate_at_bytes: Keyword.fetch!(opts, :rotate_at_bytes),
       call_timeout_ms: Keyword.fetch!(opts, :call_timeout_ms),
       max_wait_ms: Keyword.fetch!(opts, :max_wait_ms),
       ends: Keyword.fetch!(opts, :ends),
       boot: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
       number: newest(root),
       remembered: remembered,
       left: left
     }}
  end

  @impl true
  def handle_call({:call, ref, name, args, call_id, task}, from, state) do
    cond do
      call_id != nil and not call_id?(call_id) ->
        {:reply, refused("call_id must be 1 to 60 letters, digits, _ or -"), state}

      not MapSet.member?(state.tools, name) ->
        {:reply, refused("there is no such tool here"), state}

      not is_map(args) ->
        {:reply, refused("the arguments are not an object"), state}

      why = unfit(args) ->
        {:reply, refused(why), state}

      true ->
        digest = if call_id, do: digest(args)
        call = %{name: name, args: args, call_id: call_id, digest: digest, task: task}
        take(call, ref, from, state)
    end
  end

  def handle_call({:cancel, ref}, _from, state) do
    if state.current && asked?(state.current, ref) do
      {:reply, :ok, stop(state)}
    else
      {cancelled, queue} = Enum.split_with(state.queue, &asked?(&1, ref))
      for call <- cancelled, do: answer(call, refused("cancelled before it ran"))
      {:reply, :ok, %{state | queue: queue}}
    end
  end

  def handle_call({:wanted?, input}, _from, state) do
    wanted = match?(%{input: ^input, cancelled: false}, state.current)
    {:reply, wanted, state}
  end

  def handle_call(:status, _from, state) do
    status = %{
      "access" => Atom.to_string(state.access),
      "session" => name(state.number),
      "running" => state.current && state.current.name,
      "task" => state.current && state.current.task,
      "waiting" => length(state.queue)
    }

    {:reply, status, state}
  end

  def handle_call(:running_task, _from, state),
    do: {:reply, state.current && state.current.task, state}

  def handle_call(:end_left, _from, state) do
    for session <- state.left do
      _ = Host.cancel(state.host, session)
      retire(state, session)
    end

    # It starts no process: the supervisor goes on to the next child.
    {:reply, :ignore, %{state | left: []}}
  end

  # A call that still runs in the task's session ends first, and `finish/2` stops it then.
  def handle_call({:reported, task}, _from, state) do
    session = task_session(task)
    _ = unless match?(%{session: ^session}, state.current), do: retire(state, session)
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:result, input, message}, %{current: %{input: input} = current} = state),
    do: {:noreply, %{state | current: %{current | result: message}}}

  def handle_cast({:result, _input, _message}, state), do: {:noreply, state}

  @impl true
  def handle_info(
        {:wanda, session, {:turn_ended, reason}},
        %{current: %{session: session} = current} = state
      ) do
    case outcome(state, current, reason) do
      # An earlier turn's end, which was still on its way.
      :pending -> {:noreply, state}
      result -> {:noreply, state |> finish(result) |> next()}
    end
  end

  def handle_info({:deadline, input}, %{current: %{input: input} = current} = state) do
    # Before the cancel: from here on no approval can start the call.
    result =
      if Approvals.expire(state.approvals),
        do: refused("nobody approved it in time"),
        else: failed("may_have_had_effects", "the call did not finish in time")

    _ = Host.cancel(state.host, current.session)
    {:noreply, state |> finish(result) |> next()}
  end

  def handle_info({:DOWN, watch, :process, _caller, _reason}, state) do
    case state.current && leave(state.current, watch) do
      :stop ->
        {:noreply, stop(state)}

      {:stay, current} ->
        {:noreply, %{state | current: current}}

      nil ->
        {:noreply, %{state | queue: Enum.flat_map(state.queue, &waiting_without(&1, watch))}}
    end
  end

  # Deltas, output, and the ends of turns that nobody waits for.
  def handle_info(_message, state), do: {:noreply, state}

  # Joins the call of the same id, gives what became of it, or queues it.
  defp take(%{call_id: nil} = call, ref, from, state), do: enqueue(call, ref, from, state)

  defp take(%{call_id: id} = call, ref, from, state) do
    case in_flight(state, id) || Map.get(state.remembered, id) do
      nil ->
        enqueue(call, ref, from, state)

      %{name: name, digest: digest, task: task} = known
      when name == call.name and digest == call.digest and task == call.task ->
        if is_map_key(known, :waiters),
          do: {:noreply, join(state, id, waiter(ref, from))},
          else: {:reply, recorded(state, known.session, id), state}

      _other ->
        {:reply, refused("this call_id was used for another call"), state}
    end
  end

  defp enqueue(call, ref, from, state) do
    cond do
      length(state.queue) >= @max_waiting ->
        {:reply, refused("too many calls are waiting"), state}

      why = task_refusal(state, call.task) ->
        {:reply, refused(why), state}

      true ->
        call = Map.merge(call, %{waiters: [waiter(ref, from)], arrived: now()})
        {:noreply, next(%{state | queue: state.queue ++ [call]})}
    end
  end

  defp in_flight(%{current: %{call_id: id} = current}, id), do: current
  defp in_flight(state, id), do: Enum.find(state.queue, &(&1.call_id == id))

  defp join(%{current: %{call_id: id} = current} = state, id, waiter),
    do: %{state | current: add(current, waiter)}

  defp join(state, id, waiter) do
    queue = Enum.map(state.queue, &if(&1.call_id == id, do: add(&1, waiter), else: &1))
    %{state | queue: queue}
  end

  defp add(call, waiter), do: %{call | waiters: call.waiters ++ [waiter]}

  # A caller that has gone is monitored, so that a call without an id can end with it.
  defp waiter(ref, {caller, _tag} = from),
    do: %{ref: ref, from: from, watch: Process.monitor(caller)}

  defp asked?(call, ref), do: Enum.any?(call.waiters, &(&1.ref == ref))

  # What becomes of a call when the caller behind `watch` goes: nil where it is not one of its own.
  defp leave(call, watch) do
    case Enum.split_with(call.waiters, &(&1.watch == watch)) do
      {[], _waiters} -> nil
      {_gone, _waiters} when call.call_id == nil -> :stop
      {_gone, waiters} -> {:stay, %{call | waiters: waiters}}
    end
  end

  defp waiting_without(call, watch) do
    case leave(call, watch) do
      nil -> [call]
      :stop -> []
      {:stay, call} -> [call]
    end
  end

  # Ends the running turn, which says so to the subscribers: that is when its callers are answered.
  defp stop(%{current: current} = state) do
    state = %{state | current: %{current | cancelled: true}}
    _ = Host.cancel(state.host, current.session)
    state
  end

  defp next(%{current: nil, queue: [call | queue]} = state) do
    state = %{state | queue: queue}
    left = state.call_timeout_ms - (now() - call.arrived)

    # A call that could not finish before its caller stops waiting is not begun.
    if left < min(@least_ms, div(state.call_timeout_ms, 4)) do
      answer(call, refused("not run: Wanda was busy with other calls for too long"))
      next(state)
    else
      margin = min(@margin_ms, div(state.call_timeout_ms, 10))
      args = clamp(call.name, call.args, min(state.max_wait_ms, left - margin))
      begin(state, Map.merge(call, %{args: args, left: left, ends: now() + left - margin}))
    end
  end

  defp next(state), do: state

  # The task may have been finished, or its journal filled, while the call waited.
  defp begin(state, call) do
    case session_for(state, call.task) do
      {:ok, session, state} ->
        case give(state, session, call, 0) do
          {:ok, state} -> state
          {:error, reason, state} -> abandon(state, call, reason) |> next()
        end

      {:error, why} ->
        answer(call, refused(why))
        next(state)
    end
  end

  defp session_for(state, nil) do
    state =
      if journal_bytes(state, name(state.number)) >= state.rotate_at_bytes,
        do: rotate(state, "the last one was full"),
        else: state

    session = name(state.number)
    {:ok, session, subscribe(state, session)}
  end

  # A task's session is never left for another, so that all of a task is in one journal.
  defp session_for(state, task) do
    session = task_session(task)

    cond do
      why = task_refusal(state, task) ->
        {:error, why}

      journal_bytes(state, session) >= state.rotate_at_bytes ->
        {:error, "the task's journal is full"}

      true ->
        {:ok, session, subscribe(state, session)}
    end
  end

  # Why a call of this task cannot run, or nil.
  defp task_refusal(_state, nil), do: nil

  defp task_refusal(state, task) when is_binary(task) do
    case Tasks.get(state.tasks, task) do
      {:ok, %{"status" => "taken"}} -> nil
      {:ok, %{"status" => "queued"}} -> "take the task first"
      {:ok, _finished} -> "the task is finished"
      {:error, _status, _message} -> "there is no such task"
    end
  end

  defp task_refusal(_state, _not_an_id), do: "there is no such task"

  defp give(state, session, call, attempt) do
    input = if call.call_id, do: "c-" <> call.call_id, else: "#{state.boot}-#{state.seq}"

    # In place before the input is given: the turn may ask whether it is still wanted.
    current =
      call
      |> Map.take([:name, :call_id, :digest, :task, :waiters])
      |> Map.merge(%{input: input, session: session, result: nil, cancelled: false, timer: nil})

    state = %{state | seq: state.seq + 1, current: current}
    :atomics.put(state.ends, 1, call.ends)
    asked = %{"name" => call.name, "args" => call.args}
    asked = if call.call_id, do: Map.put(asked, "digest", call.digest), else: asked

    taken =
      Host.input(state.host, session, %{
        id: input,
        lane: :steering,
        source: :operator,
        content: %{"call" => asked}
      })

    case taken do
      :ok ->
        timer = Process.send_after(self(), {:deadline, input}, call.left)
        {:ok, remember(%{state | current: %{current | timer: timer}}, current)}

      {:error, reason} when reason in @spent and attempt == 0 and call.task == nil ->
        state = rotate(%{state | current: nil}, "the last one could not take more")
        session = name(state.number)
        give(subscribe(state, session), session, call, attempt + 1)

      # The session may have taken it, so its id is not run again.
      {:error, :interrupted} ->
        {:error, :interrupted, %{remember(state, current) | current: nil}}

      {:error, reason} ->
        {:error, reason, %{state | current: nil}}
    end
  end

  defp remember(state, %{call_id: nil}), do: state

  defp remember(state, current) do
    known = Map.take(current, [:name, :digest, :task, :session])
    %{state | remembered: Map.put(state.remembered, current.call_id, known)}
  end

  defp abandon(state, call, reason) do
    answer(call, refused("Wanda could not take the call: #{inspect(reason)}"))
    state
  end

  defp finish(%{current: current} = state, result) do
    _ = if current.timer, do: Process.cancel_timer(current.timer)
    state = tell(state, current, result)

    # A task that was reported while its call ran.
    _ = if current.task && task_refusal(state, current.task), do: retire(state, current.session)

    %{state | current: nil}
  end

  # The notice is about the files that the bridge's own session has read, so it goes with a call of
  # that session, and waits for one whose caller hears it.
  defp tell(%{notice: notice} = state, %{task: nil} = current, result) when notice != nil do
    answer(current, Map.put(result, "notice", notice))

    if current.cancelled or current.waiters == [],
      do: state,
      else: %{state | notice: nil}
  end

  defp tell(state, current, result) do
    answer(current, result)
    state
  end

  defp answer(call, result) do
    Enum.each(call.waiters, fn waiter ->
      Process.demonitor(waiter.watch, [:flush])
      GenServer.reply(waiter.from, result)
    end)
  end

  # What the current call came to, now that a turn has ended.
  defp outcome(_state, %{result: %{} = message}, _reason), do: told(message)

  defp outcome(state, %{input: input} = current, reason) do
    case Host.status(state.host, current.session) do
      {:ok, projection} ->
        cond do
          Enum.any?(projection.queue, &(&1["id"] == input)) -> :pending
          projection.turn != nil -> :pending
          message = answer_to(projection.messages, input) -> told(message)
          true -> unanswered(current, reason)
        end

      {:error, why} ->
        unread(why)
    end
  end

  # What the journal holds of a call that is over.
  defp recorded(state, session, call_id) do
    input = "c-" <> call_id

    case Host.status(state.host, session) do
      {:ok, projection} ->
        cond do
          message = answer_to(projection.messages, input) ->
            told(message)

          holds?(projection, input) ->
            failed("may_have_had_effects", "the call was interrupted and is not run again")

          true ->
            failed("unknown", "the call's answer is no longer kept; it is not run again")
        end

      {:error, why} ->
        unread(why)
    end
  end

  defp holds?(projection, input),
    do:
      MapSet.member?(projection.admitted, input) or
        Enum.any?(projection.queue, &(&1["id"] == input))

  # The messages are newest first. The result of an input is between it and the next one.
  defp answer_to(messages, input) do
    {newer, older} =
      Enum.split_while(messages, &(not (&1["role"] == "user" and &1["id"] == input)))

    if older != [] do
      newer
      |> Enum.reverse()
      |> Enum.take_while(&(&1["role"] != "user"))
      |> Enum.find(&(&1["role"] == "tool"))
    end
  end

  defp unread(why), do: failed("unknown", "the session cannot be read (#{inspect(why)})")

  defp unanswered(%{cancelled: true}, _reason), do: failed("not_executed", "cancelled")

  defp unanswered(_current, reason),
    do: failed("not_executed", "the turn ended without a result: #{reason}")

  defp told(%{"status" => status} = message) do
    result = %{"ok" => status == "ok", "status" => status, "content" => message["content"]}

    case message["why"] do
      nil -> result
      why -> Map.put(result, "why", why)
    end
  end

  defp failed(status, content), do: %{"ok" => false, "status" => status, "content" => content}
  defp refused(content), do: failed("not_executed", content)

  # Why no session would take these arguments, or nil.
  defp unfit(args) do
    if byte_size(JSON.encode!(args)) > @max_args_bytes, do: "the arguments are too large"
  rescue
    _error -> "the arguments have no JSON form"
  end

  defp call_id?(call_id), do: is_binary(call_id) and Regex.match?(@call_id, call_id)

  defp digest(args) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(args, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  # A command or a wait ends before its caller stops waiting, also one that names no time. A job
  # goes on for as long as it asks.
  defp clamp(name, args, most) when name in @waits do
    case Map.get(args, "timeout_ms", Map.fetch!(@default_ms, name)) do
      timeout when is_integer(timeout) -> Map.put(args, "timeout_ms", min(timeout, most))
      _other -> args
    end
  end

  defp clamp(_name, args, _most), do: args

  defp now, do: System.monotonic_time(:millisecond)

  defp rotate(state, why) do
    number = state.number + 1
    notice = "A new Wanda session started (#{why}): read files again before you change them."
    retire(state, name(state.number))
    prune(state.state, number - @kept + 1)
    %{state | number: number, notice: notice}
  end

  # The session that is left holds its whole journal in memory until it is stopped. The host has
  # no call for that, so its warden is found by the names that `Wanda.Host` gives its parts.
  defp retire(state, session) do
    case Registry.lookup(Module.concat(state.host, Registry), session) do
      [{warden, _value}] ->
        _ = DynamicSupervisor.terminate_child(Module.concat(state.host, Sessions), warden)
        :ok

      [] ->
        :ok
    end
  end

  # A journal holds what was read and run, so only the newest few are kept.
  defp prune(state, oldest_kept) do
    for number <- numbers(state), number < oldest_kept do
      # What cannot be removed now is tried again at the next new session.
      _ = File.rm_rf(Path.join(state, name(number)))
    end

    :ok
  end

  defp subscribe(state, session) do
    if MapSet.member?(state.subscribed, session) do
      state
    else
      :ok = Host.subscribe(state.host, session)
      %{state | subscribed: MapSet.put(state.subscribed, session)}
    end
  end

  defp journal_bytes(state, session) do
    case File.stat(Journal.path(Path.join(state.state, session))) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _none} -> 0
    end
  end

  # The call ids of the journals that are kept, and the sessions that are in the middle of a turn.
  # A journal that cannot be read is skipped: its session does not start either.
  defp read_kept(root) do
    for session <- entries(root),
        Regex.match?(@session, session),
        {:ok, commits} <- [Journal.read(Path.join(root, session))],
        {:ok, projection} <- [Projection.load(commits)],
        reduce: {%{}, []} do
      {remembered, left} ->
        left = if projection.turn, do: [session | left], else: left
        {Map.merge(remembered, call_ids(projection, session)), left}
    end
  end

  # The inputs that are waiting have no role yet.
  defp call_ids(projection, session) do
    for message <- projection.queue ++ projection.messages,
        Map.get(message, "role", "user") == "user",
        %{"id" => "c-" <> call_id, "content" => %{"call" => call}} <- [message],
        into: %{} do
      known = %{name: call["name"], digest: call["digest"], session: session}
      {call_id, Map.put(known, :task, task_of(session))}
    end
  end

  defp task_of("task-" <> task), do: task
  defp task_of(_session), do: nil

  defp name(number), do: "bridge-#{number}"

  defp task_session(task), do: "task-" <> task

  # The session that was last in use, so that what was read before a restart still counts.
  defp newest(state), do: Enum.max(numbers(state), fn -> 1 end)

  defp numbers(state), do: state |> entries() |> Enum.flat_map(&numbered/1)

  defp entries(state) do
    case File.ls(state) do
      {:ok, entries} -> entries
      {:error, _none} -> []
    end
  end

  # The number of a session's directory, or nothing for another entry.
  defp numbered(entry) do
    case Regex.run(~r/\Abridge-([1-9][0-9]{0,8})\z/, entry) do
      [_all, number] -> [String.to_integer(number)]
      nil -> []
    end
  end
end
