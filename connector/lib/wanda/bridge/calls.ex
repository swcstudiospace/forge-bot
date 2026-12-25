# Origin: wanda
defmodule Wanda.Bridge.Calls do
  @moduledoc """
  Takes the calls of a bridge to its Wanda session, one turn at a time, and gives each caller what
  its call came to.

  One call is in the session at a time, so that a result can only be its own. The session is left
  for a new one before its journal is full.
  """

  use GenServer

  alias Wanda.{Host, Journal}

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
  # A session that cannot take anything more is left for a new one.
  # How many sessions' journals stay on disk.
  @kept 4
  @spent [:crashed, :gave_up, :corrupt, :locked, :journal_full]

  defstruct [
    :host,
    :state,
    :access,
    :tools,
    :rotate_at_bytes,
    :call_timeout_ms,
    :max_wait_ms,
    :boot,
    :session,
    :number,
    :notice,
    :current,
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

  @impl true
  def init(opts) do
    {:ok,
     %__MODULE__{
       host: Keyword.fetch!(opts, :host),
       state: Keyword.fetch!(opts, :state),
       access: Keyword.fetch!(opts, :access),
       tools: MapSet.new(Keyword.fetch!(opts, :tools), & &1["name"]),
       rotate_at_bytes: Keyword.fetch!(opts, :rotate_at_bytes),
       call_timeout_ms: Keyword.fetch!(opts, :call_timeout_ms),
       max_wait_ms: Keyword.fetch!(opts, :max_wait_ms),
       boot: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
       number: newest(Keyword.fetch!(opts, :state))
     }}
  end

  @impl true
  def handle_call({:call, ref, name, args}, from, state) do
    cond do
      not MapSet.member?(state.tools, name) ->
        {:reply, refused("there is no such tool here"), state}

      length(state.queue) >= @max_waiting ->
        {:reply, refused("too many calls are waiting"), state}

      not is_map(args) ->
        {:reply, refused("the arguments are not an object"), state}

      why = unfit(args) ->
        {:reply, refused(why), state}

      true ->
        # A call whose caller has gone is not run, or is stopped.
        {caller, _tag} = from
        watch = Process.monitor(caller)
        call = %{ref: ref, name: name, args: args, from: from, watch: watch, arrived: now()}
        {:noreply, next(%{state | queue: state.queue ++ [call]})}
    end
  end

  def handle_call({:cancel, ref}, _from, %{current: %{ref: ref} = current} = state) do
    state = %{state | current: %{current | cancelled: true}}
    # The turn ends, and says so to the subscribers, which is when the caller is answered.
    _ = Host.cancel(state.host, state.session)
    {:reply, :ok, state}
  end

  def handle_call({:cancel, ref}, _from, state) do
    case Enum.split_with(state.queue, &(&1.ref == ref)) do
      {[], _queue} ->
        {:reply, :ok, state}

      {cancelled, queue} ->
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
      "session" => state.session || name(state.number),
      "running" => state.current && state.current.name,
      "waiting" => length(state.queue)
    }

    {:reply, status, state}
  end

  @impl true
  def handle_cast({:result, input, message}, %{current: %{input: input} = current} = state),
    do: {:noreply, %{state | current: %{current | result: message}}}

  def handle_cast({:result, _input, _message}, state), do: {:noreply, state}

  @impl true
  def handle_info(
        {:wanda, session, {:turn_ended, reason}},
        %{session: session, current: %{} = current} = state
      ) do
    case outcome(state, current, reason) do
      # An earlier turn's end, which was still on its way.
      :pending -> {:noreply, state}
      result -> {:noreply, state |> finish(result) |> next()}
    end
  end

  def handle_info({:deadline, input}, %{current: %{input: input}} = state) do
    _ = Host.cancel(state.host, state.session)
    result = failed("may_have_had_effects", "the call did not finish in time")
    {:noreply, state |> finish(result) |> next()}
  end

  def handle_info(
        {:DOWN, watch, :process, _caller, _reason},
        %{current: %{watch: watch} = current} = state
      ) do
    state = %{state | current: %{current | cancelled: true}}
    _ = Host.cancel(state.host, state.session)
    {:noreply, state}
  end

  def handle_info({:DOWN, watch, :process, _caller, _reason}, state),
    do: {:noreply, %{state | queue: Enum.reject(state.queue, &(&1.watch == watch))}}

  # Deltas, output, and the ends of turns that nobody waits for.
  def handle_info(_message, state), do: {:noreply, state}

  defp next(%{current: nil, queue: [call | queue]} = state) do
    state = %{state | queue: queue}
    left = state.call_timeout_ms - (now() - call.arrived)

    # A call that could not finish before its caller stops waiting is not begun.
    if left < min(@least_ms, div(state.call_timeout_ms, 4)) do
      answer(call, refused("not run: Wanda was busy with other calls for too long"))
      next(state)
    else
      margin = min(@margin_ms, div(state.call_timeout_ms, 10))
      call = %{call | args: clamp(call.name, call.args, min(state.max_wait_ms, left - margin))}

      case give(usable_session(state), Map.put(call, :left, left), 0) do
        {:ok, state} -> state
        {:error, reason, state} -> abandon(state, call, reason) |> next()
      end
    end
  end

  defp next(state), do: state

  defp give(state, call, attempt) do
    input = "#{state.boot}-#{state.seq}"

    # In place before the input is given: the turn may ask whether it is still wanted.
    current =
      call
      |> Map.take([:ref, :name, :from, :watch])
      |> Map.merge(%{input: input, result: nil, cancelled: false, timer: nil})

    state = %{state | seq: state.seq + 1, current: current}

    taken =
      Host.input(state.host, state.session, %{
        id: input,
        lane: :steering,
        source: :operator,
        content: %{"call" => %{"name" => call.name, "args" => call.args}}
      })

    case taken do
      :ok ->
        timer = Process.send_after(self(), {:deadline, input}, call.left)
        {:ok, %{state | current: %{state.current | timer: timer}}}

      {:error, reason} when reason in @spent and attempt == 0 ->
        state = rotate(%{state | current: nil}, "the last one could not take more")
        give(state, call, attempt + 1)

      {:error, reason} ->
        {:error, reason, %{state | current: nil}}
    end
  end

  defp abandon(state, call, reason) do
    answer(call, refused("Wanda could not take the call: #{inspect(reason)}"))
    state
  end

  defp finish(%{current: current} = state, result) do
    _ = if current.timer, do: Process.cancel_timer(current.timer)

    result =
      if state.notice, do: Map.put(result, "notice", state.notice), else: result

    answer(current, result)
    # A caller that cancelled has gone, so the next one is told.
    %{state | current: nil, notice: if(current.cancelled, do: state.notice)}
  end

  defp answer(call, result) do
    Process.demonitor(call.watch, [:flush])
    GenServer.reply(call.from, result)
  end

  # What the current call came to, now that a turn has ended.
  defp outcome(_state, %{result: %{} = message}, _reason), do: told(message)

  defp outcome(state, %{input: input} = current, reason) do
    case Host.status(state.host, state.session) do
      {:ok, projection} ->
        cond do
          Enum.any?(projection.queue, &(&1["id"] == input)) -> :pending
          projection.turn != nil -> :pending
          message = answer_to(projection.messages, input) -> told(message)
          true -> unanswered(current, reason)
        end

      {:error, why} ->
        failed("unknown", "the session cannot be read (#{inspect(why)})")
    end
  end

  # The messages are newest first. The result of this input is newer than it.
  defp answer_to(messages, input) do
    {newer, older} =
      Enum.split_while(messages, &(not (&1["role"] == "user" and &1["id"] == input)))

    if older != [], do: Enum.find(newer, &(&1["role"] == "tool"))
  end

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

  defp usable_session(state) do
    state =
      if journal_bytes(state) >= state.rotate_at_bytes,
        do: rotate(state, "the last one was full"),
        else: %{state | session: name(state.number)}

    subscribe(state)
  end

  defp rotate(state, why) do
    number = state.number + 1
    notice = "A new Wanda session started (#{why}): read files again before you change them."
    retire(state, name(state.number))
    prune(state.state, number - @kept + 1)
    subscribe(%{state | number: number, session: name(number), notice: notice})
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

  defp subscribe(%{session: session} = state) do
    if MapSet.member?(state.subscribed, session) do
      state
    else
      :ok = Host.subscribe(state.host, session)
      %{state | subscribed: MapSet.put(state.subscribed, session)}
    end
  end

  defp journal_bytes(state) do
    case File.stat(Journal.path(Path.join(state.state, name(state.number)))) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _none} -> 0
    end
  end

  defp name(number), do: "bridge-#{number}"

  # The session that was last in use, so that what was read before a restart still counts.
  defp newest(state), do: Enum.max(numbers(state), fn -> 1 end)

  defp numbers(state) do
    case File.ls(state) do
      {:ok, entries} -> Enum.flat_map(entries, &numbered/1)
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
