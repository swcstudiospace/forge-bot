# Origin: wanda
defmodule Wanda.Guest do
  @moduledoc """
  The host's end of one executor, which serves one work tree (docs/EXECUTOR.md).

  It starts the executor as a child process with an empty environment and a token made for that
  start. Run on the host itself that keeps file requests inside the tree and nothing else in, so a
  command can do whatever the host's user can. `Wanda.Guests` instead runs the executor in a guest
  machine, and starts here the program that carries its input and output.

  Any process may make requests. A request whose caller dies is killed in the guest. When the
  executor dies this process stops, every waiting caller is told, and a supervisor starts another.
  An executor that no longer reads, or no longer answers, stops it too, as `:unresponsive`.
  """

  use GenServer

  @version 1
  @max_frame 8_388_608
  @greet_within 10_000
  @restart_within 2_000
  @answer_within 60_000
  # How long the guest may take to accept a message, and the executor to answer a kill.
  @hand_over 30_000
  @kill_within 10_000

  @type failure :: {:error, code :: String.t(), message :: String.t()}

  @doc """
  Options: `executor` (the program), `root` (the work tree) and optionally `name`. For a program
  that reaches an executor elsewhere: `args` in place of `--root`, `env` (pairs of strings that the
  program is given) and `token_by`. `:env` puts the token in the environment and is the default;
  `:frame` sends it as a first frame instead, for a program that takes `--token-frame` and no
  token in its environment. `greet_within` and `kill_within` are how many milliseconds the executor
  may take to greet and to answer a kill.
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Makes one request and gives its result."
  @spec request(GenServer.server(), String.t(), map(), keyword()) :: {:ok, map()} | failure()
  def request(guest, op, fields, opts \\ []) do
    {result, nil} = stream(guest, op, fields, nil, fn _name, _data, nil -> nil end, opts)
    result
  end

  @doc """
  Makes one request and folds its output, as it arrives, into `acc` with `fun`. `timeout` is how
  long to wait for the answer before giving up and killing the request. With `interrupt`, the id of
  a call, a `{:wanda_interrupt, id}` message asks the guest to end the request, whose answer still
  comes. `hand_over` is how long the guest may take to accept a message before it is stopped.
  """
  @spec stream(
          GenServer.server(),
          String.t(),
          map(),
          acc,
          (String.t(), binary(), acc -> acc),
          keyword()
        ) :: {{:ok, map()} | failure(), acc}
        when acc: term()
  def stream(guest, op, fields, acc, fun, opts \\ []) do
    case locate(guest, now() + @restart_within) do
      nil ->
        {unavailable(), acc}

      pid ->
        monitor = Process.monitor(pid)
        within = Keyword.get(opts, :hand_over, @hand_over)
        ref = make_ref()

        try do
          case tell(pid, {:request, op, fields, ref}, within) do
            {:error, :hand_over} ->
              flush_call(ref)
              if Process.alive?(pid), do: GenServer.cast(pid, {:cancel_hand_over, ref})
              {unavailable(), acc}

            {:error, :gone} ->
              {unavailable(), acc}

            {:ok, id} ->
              deadline = now() + Keyword.get(opts, :timeout, @answer_within)

              wait = %{
                pid: pid,
                id: id,
                monitor: monitor,
                deadline: deadline,
                hand_over: within,
                interrupt: Keyword.get(opts, :interrupt)
              }

              await(wait, acc, fun)

            {:ok, refused} ->
              {refused, acc}
          end
        catch
          :exit, _reason -> {unavailable(), acc}
        after
          Process.demonitor(monitor, [:flush])
        end
    end
  end

  # A guest that does not take a message in time is not killed for it: merely being slow
  # (or suspended) does not lose every other job it tracks. The call stays queued, so the
  # caller undoes it by ref (a request) or by id (an abandon) once the guest takes it;
  # those queued messages arrive after the call from the same process, so the undo still
  # lands. An interrupt that is taken late is a no-op once the request has ended.
  defp tell(pid, message, within) do
    {:ok, GenServer.call(pid, message, within)}
  catch
    # Only a timeout means the call may still be queued in the guest; a guest that
    # is gone (or restarting) will never take it, so there is nothing to undo.
    :exit, {:timeout, _reason} -> {:error, :hand_over}
    :exit, _reason -> {:error, :gone}
  end

  # A reply to a timed-out call can still land here; drop it so it is not mistaken
  # for a later message.
  defp flush_call(ref) do
    receive do
      {^ref, _reply} -> :ok
    after
      0 -> :ok
    end
  end

  # A guest that its supervisor is starting again is waited for: nothing has been sent to it yet.
  defp locate(guest, deadline) do
    with nil <- GenServer.whereis(guest),
         true <- now() < deadline do
      Process.sleep(10)
      locate(guest, deadline)
    else
      false -> nil
      found -> found
    end
  end

  defp await(%{pid: pid, id: id, monitor: monitor, interrupt: interrupt} = wait, acc, fun) do
    receive do
      {:wanda_interrupt, ^interrupt} when is_binary(interrupt) ->
        case tell(pid, {:interrupt, id}, wait.hand_over) do
          {:ok, :ok} -> await(wait, acc, fun)
          {:error, :hand_over} -> {unavailable(), acc}
        end

      {:wanda_guest, ^pid, ^id, {:output, name, data}} ->
        await(wait, fun.(name, data, acc), fun)

      {:wanda_guest, ^pid, ^id, {:final, result}} ->
        {result, acc}

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        {unavailable(), acc}
    after
      max(wait.deadline - now(), 0) ->
        # Flush whatever is already here even if abandon timed out: its queued
        # call carries this id only, so the guest still abandons this request.
        _ = tell(pid, {:abandon, id}, wait.hand_over)
        flush(pid, id)

        {{:error, "timeout", "the guest did not answer"}, acc}
    end
  end

  defp flush(pid, id) do
    receive do
      {:wanda_guest, ^pid, ^id, _late} -> flush(pid, id)
    after
      0 -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp unavailable, do: {:error, "unavailable", "the guest is not available"}

  @impl true
  def init(opts) do
    executor = Keyword.fetch!(opts, :executor)
    token_by = Keyword.get(opts, :token_by, :env)

    args =
      Keyword.get_lazy(opts, :args, fn -> root_args(token_by, Keyword.fetch!(opts, :root)) end)

    token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    unset = for {name, _value} <- System.get_env(), do: {to_charlist(name), false}

    given =
      for {name, value} <- Keyword.get(opts, :env, []),
          do: {to_charlist(name), to_charlist(value)}

    {secret, first} =
      case token_by do
        :env -> {[{~c"WANDA_EXECUTOR_TOKEN", to_charlist(token)}], []}
        :frame -> {[], [token]}
      end

    # Standard error is not part of the port: what the executor logs goes to the host's own.
    options = [
      :binary,
      :exit_status,
      :use_stdio,
      packet: 4,
      args: args,
      env: unset ++ given ++ secret
    ]

    with {:ok, port} <- open(executor, options),
         :ok <- greet(port, token, first, Keyword.get(opts, :greet_within, @greet_within)) do
      # `started` holds the job of each caller of `job_start` that may still be on its way, and
      # `probe` the kill whose answer shows that the executor still listens.
      state = %{port: port, next: 1, pending: %{}, started: %{}, probe: nil}
      {:ok, Map.put(state, :kill_within, Keyword.get(opts, :kill_within, @kill_within))}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp root_args(:frame, root), do: ["--token-frame", "--root", root]
  defp root_args(:env, root), do: ["--root", root]

  defp open(executor, options) do
    {:ok, Port.open({:spawn_executable, executor}, options)}
  rescue
    error in ErlangError -> {:error, {:executor, error.original}}
  end

  defp greet(port, token, first, within) do
    hello = JSON.encode!(%{type: "hello", v: @version, token: token})
    Enum.each(first ++ [hello], &(true = Port.command(port, &1)))

    receive do
      {^port, {:data, frame}} ->
        case JSON.decode(frame) do
          {:ok, %{"type" => "hello", "v" => @version}} -> :ok
          _other -> {:error, :refused}
        end

      {^port, {:exit_status, status}} ->
        {:error, {:executor_exit, status}}
    after
      within -> {:error, :greeting_timeout}
    end
  end

  @impl true
  def handle_call({:request, op, fields, ref}, {caller, _tag}, state),
    do: request(op, fields, ref, caller, state)

  def handle_call({:request, op, fields}, {caller, _tag}, state),
    do: request(op, fields, nil, caller, state)

  defp request(op, fields, ref, caller, state) do
    # A caller that gave up (or died) while this sat queued must not start work:
    # its undo cast lands only after this call, by mailbox order.
    if Process.alive?(caller), do: do_request(op, fields, ref, caller, state),
      else: {:reply, {:error, "unavailable", "the guest is not available"}, state}
  end

  defp do_request(op, fields, ref, caller, state) do
    id = "r#{state.next}"

    case frame(Map.merge(fields, %{"id" => id, "op" => op})) do
      {:ok, frame} ->
        command(state, frame)
        monitor = Process.monitor(caller)
        # Whose job a `job_start` makes, which ending it has to say.
        entry = %{
          caller: caller,
          monitor: monitor,
          seq: 0,
          op: op,
          owner: fields["owner"],
          job: fields["job"],
          ref: ref
        }

        state = %{state | next: state.next + 1, pending: Map.put(state.pending, id, entry)}
        {:reply, {:ok, id}, state}

      refused ->
        {:reply, refused, state}
    end
  end

  # A hand-over the caller gave up on: the queued request was taken after all (it precedes
  # this cast in the mailbox), so undo it by its ref. Already finished: nothing to undo.
  def handle_cast({:cancel_hand_over, ref}, state) when is_reference(ref) do
    case Enum.find(state.pending, fn {_id, entry} -> entry[:ref] == ref end) do
      {id, _entry} -> {:noreply, abandon(state, id)}
      nil -> {:noreply, state}
    end
  end

  # A legacy request carried no ref, so a late undo cannot name it.
  def handle_cast({:cancel_hand_over, _ref}, state), do: {:noreply, state}

  def handle_call({:abandon, id}, _from, state), do: {:reply, :ok, abandon(state, id)}

  def handle_call({:interrupt, id}, _from, state) do
    state = if is_map_key(state.pending, id), do: kill(state, id), else: state
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({port, {:data, frame}}, %{port: port} = state) do
    case JSON.decode(frame) do
      {:ok, %{"id" => id, "type" => "final"} = final} ->
        case heard(state, id) do
          {:ok, state} -> {:noreply, finish(state, id, final)}
          {:stop, state} -> {:stop, :unresponsive, state}
        end

      {:ok, %{"id" => id, "type" => name, "seq" => seq, "data_b64" => data}}
      when name in ["stdout", "stderr"] and is_binary(data) ->
        output(state, id, name, seq, Base.decode64(data))

      _other ->
        {:stop, :protocol, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: {:stop, {:executor_exit, status}, state}

  def handle_info({:silent, id}, %{probe: {id, _timer, _deadline, _target}} = state),
    do: {:stop, :unresponsive, state}

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state)
      when is_map_key(state.started, monitor) do
    {{job, owner, _id}, started} = Map.pop(state.started, monitor)
    state = %{state | started: started}

    if reason == :normal,
      do: {:noreply, state},
      else: {:noreply, end_job(state, job, owner)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.pending, fn {_id, entry} -> entry.monitor == monitor end) do
      {id, _entry} -> {:noreply, abandon(state, id)}
      nil -> {:noreply, state}
    end
  end

  # A stale `{:silent, id}` (its timer fired, then an answer cleared the probe): not a
  # live probe, so it must never stop the guest.
  def handle_info({:silent, _id}, state), do: {:noreply, state}

  def handle_info(_message, state), do: {:noreply, state}

  # The frames of one request are numbered from 1. One that is missing or cannot be read means
  # that what the guest says can no longer be trusted.
  defp output(state, id, name, seq, decoded) do
    # Any frame bearing the probe's id shows the executor still answers, not only `final`.
    case heard(state, id) do
      {:stop, state} ->
        {:stop, :unresponsive, state}

      {:ok, state} ->
        case {state.pending[id], decoded} do
          # A request that nobody waits for any more.
          {nil, _decoded} ->
            {:noreply, state}

          # An abandoned request's frames are still numbered: a bad seq is a
          # protocol break here as everywhere, not output to drop silently.
          {%{caller: nil, seq: last}, {:ok, _bytes}} when seq == last + 1 ->
            {:noreply, put_in(state.pending[id].seq, seq)}

          {%{seq: last} = entry, {:ok, bytes}} when seq == last + 1 ->
            send(entry.caller, {:wanda_guest, self(), id, {:output, name, bytes}})
            {:noreply, put_in(state.pending[id].seq, seq)}

          _broken ->
            {:stop, :protocol, state}
        end
    end
  end

  defp finish(state, id, final) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      # A job that was started for a caller that had gone: nobody will learn its id.
      # Any other answer whose caller gave up still ends the watch it may have made over?
      # had kept, exactly as `answered/4` does for a caller that stayed.
      {%{caller: nil} = entry, pending} ->
        answer = outcome(final)
        state = %{state | pending: pending}

        case {entry.op, answer} do
          {"job_start", {:ok, %{"job" => job}}} ->
            end_job(state, job, entry.owner)

          _other ->
            if over?(entry.op, answer),
              do: forget(state, entry.job, entry.owner),
              else: state
        end

      {entry, pending} ->
        answer = outcome(final)
        send(entry.caller, {:wanda_guest, self(), id, {:final, answer}})
        answered(%{state | pending: pending}, id, entry, answer)
    end
  end

  # A caller that has its job's id still has to hand it on. It is watched until it ends: one that
  # is killed or crashes, before or after this answer, has not, and its job is ended.
  defp answered(state, id, %{op: "job_start"} = entry, {:ok, %{"job" => job}}),
    do: %{state | started: Map.put(state.started, entry.monitor, {job, entry.owner, id})}

  defp answered(state, _id, entry, answer) do
    # The monitor of a `job_start` watch is not this request's to drop: an unrelated
    # answer must not demonitor the watch its caller still owns. `forget/3` is the
    # only place that watch is given up, and only when the job is over.
    unless is_map_key(state.started, entry.monitor),
      do: Process.demonitor(entry.monitor, [:flush])

    if over?(entry.op, answer), do: forget(state, entry.job, entry.owner), else: state
  end

  # Whether an answer about a job says that nothing of it is left to end.
  # Only an answer that says the job ended (or already had) ends the watch: `%{}` from
  # an older guest that did not kill it must not make the host forget a running job.
  # An exit code or signal says the job ended, whatever `ended_it` also says
  # ("already ended" is documented beside them): check those first.
  defp over?("job_kill", {:ok, %{"exit_code" => code}}) when is_integer(code), do: true
  defp over?("job_kill", {:ok, %{"signal" => signal}}) when is_integer(signal), do: true
  defp over?("job_kill", {:ok, %{"ended_it" => true}}), do: true
  defp over?("job_kill", {:ok, %{"ended_it" => false}}), do: false
  defp over?("job_wait", {:ok, %{"state" => "exited"}}), do: true
  defp over?(op, {:error, "not_found", _message}), do: op in ["job_kill", "job_wait"]
  defp over?(_op, _answer), do: false

  # A caller that lives long would otherwise be watched once for every job it ever started.
  defp forget(state, job, owner) do
    case Enum.find(state.started, &match?({_monitor, {^job, ^owner, _id}}, &1)) do
      {monitor, _started} ->
        Process.demonitor(monitor, [:flush])
        %{state | started: Map.delete(state.started, monitor)}

      nil ->
        state
    end
  end

  # The caller of request `id` gave up with the answer on its way: it never read the id of the job
  # that the answer named.
  defp end_unread(state, id) do
    case Enum.find(state.started, &match?({_monitor, {_job, _owner, ^id}}, &1)) do
      {monitor, {job, owner, ^id}} ->
        Process.demonitor(monitor, [:flush])
        end_job(%{state | started: Map.delete(state.started, monitor)}, job, owner)

      nil ->
        state
    end
  end

  defp outcome(%{"ok" => true, "result" => result}), do: {:ok, result}

  defp outcome(%{"error" => %{"code" => code, "message" => message}}),
    do: {:error, code, message}

  defp outcome(_final), do: {:error, "internal", "an answer that cannot be read"}

  # A job that nobody is left to end.
  defp end_job(state, job, owner) do
    fields = %{"id" => "k#{state.next}", "op" => "job_kill", "job" => job}
    {:ok, frame} = frame(if owner, do: Map.put(fields, "owner", owner), else: fields)
    command(state, frame)
    %{state | next: state.next + 1}
  end

  # Nobody waits for the request any more: what it runs is stopped and its answer is dropped. The
  # answer to a `job_start` is waited for, since a job outlives its request.
  defp abandon(state, id) do
    case state.pending[id] do
      nil ->
        end_unread(state, id)

      %{caller: nil} ->
        state

      entry ->
        Process.demonitor(entry.monitor, [:flush])
        state = put_in(state.pending[id], %{entry | caller: nil, monitor: nil})
        kill(state, id)
    end
  end

  # The answer to the kill itself has an id that nothing waits for. The executor gives it at once,
  # however busy it is, so one that does not is wedged.
  defp kill(state, target) do
    id = "k#{state.next}"
    {:ok, frame} = frame(%{"id" => id, "op" => "kill", "target" => target})
    command(state, frame)
    state = %{state | next: state.next + 1}

    # Each kill is timed on its own: a later kill replaces the probe (cancelling its
    # timer), so an executor that answered an earlier kill but not this one is caught,
    # and an answer to the earlier kill cannot clear this kill's timer.
    # A later kill replaces the probe. The old timer is cancelled and its stale
    # `{:silent, _}` (pinned by id in `handle_info/2`) can never stop the guest
    # for this kill; no message is drained from the mailbox here.
    if state.probe do
      {_old_id, timer, _deadline, _target} = state.probe
      Process.cancel_timer(timer)
    end

    deadline = now() + state.kill_within

    %{
      state
      | probe: {id, Process.send_after(self(), {:silent, id}, state.kill_within), deadline, target}
    }
  end

  # A late answer to a kill whose deadline already passed does not clear it: the
  # executor exceeded `kill_within`, by the clock, whatever the mailbox order was.
  # In time, the probe clears and its abandoned target (answer not a `job_start`,
  # whose job a later final must still end) leaves `pending`, so it cannot grow
  # without bound when the executor never sends that final.
  defp heard(%{probe: {id, timer, deadline, target}} = state, id) do
    Process.cancel_timer(timer)

    if now() > deadline do
      {:stop, state}
    else
      {:ok, drop_abandoned(%{state | probe: nil}, target)}
    end
  end

  defp heard(state, _id), do: {:ok, state}

  defp drop_abandoned(state, target) do
    case state.pending[target] do
      %{caller: nil, op: op} when op != "job_start" ->
        %{state | pending: Map.delete(state.pending, target)}

      _other ->
        state
    end
  end

  defp heard(state, _id), do: state

  defp frame(message) do
    frame = JSON.encode!(message)

    if byte_size(frame) <= @max_frame,
      do: {:ok, frame},
      else: {:error, "too_large", "the request is too large"}
  rescue
    _error -> {:error, "bad_request", "the request has no JSON form"}
  end

  # A port that has closed says so with its exit status.
  defp command(state, frame) do
    Port.command(state.port, frame)
  rescue
    ArgumentError -> false
  end
end
