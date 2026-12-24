# Origin: forge
defmodule Forge.Guest do
  @moduledoc """
  The host's end of one executor, which serves one work tree (docs/EXECUTOR.md).

  It starts the executor as a child process with an empty environment and a token made for that
  start. Run on the host itself that keeps file requests inside the tree and nothing else in, so a
  command can do whatever the host's user can. `Forge.Guests` instead runs the executor in a guest
  machine, and starts here the program that carries its input and output.

  Any process may make requests. A request whose caller dies is killed in the guest. When the
  executor dies this process stops, every waiting caller is told, and a supervisor starts another.
  """

  use GenServer

  @version 1
  @max_frame 8_388_608
  @greet_within 10_000
  @restart_within 2_000
  @answer_within 60_000

  @type failure :: {:error, code :: String.t(), message :: String.t()}

  @doc """
  Options: `executor` (the program), `root` (the work tree) and optionally `name`. For a program
  that reaches an executor elsewhere: `args` in place of `--root`, `env` (pairs of strings that the
  program is given) and `token_by: :frame`, which sends the token as a first frame instead of in the
  environment.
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
  a call, a `{:forge_interrupt, id}` message asks the guest to end the request, whose answer still
  comes.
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

        try do
          # No limit on the hand-over: a call given up here could still run.
          case GenServer.call(pid, {:request, op, fields}, :infinity) do
            {:ok, id} ->
              deadline = now() + Keyword.get(opts, :timeout, @answer_within)

              wait = %{
                pid: pid,
                id: id,
                monitor: monitor,
                deadline: deadline,
                interrupt: Keyword.get(opts, :interrupt)
              }

              await(wait, acc, fun)

            refused ->
              {refused, acc}
          end
        catch
          :exit, _reason -> {unavailable(), acc}
        after
          Process.demonitor(monitor, [:flush])
        end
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
      {:forge_interrupt, ^interrupt} when is_binary(interrupt) ->
        :ok = GenServer.call(pid, {:interrupt, id}, :infinity)
        await(wait, acc, fun)

      {:forge_guest, ^pid, ^id, {:output, name, data}} ->
        await(wait, fun.(name, data, acc), fun)

      {:forge_guest, ^pid, ^id, {:final, result}} ->
        {result, acc}

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        {unavailable(), acc}
    after
      max(wait.deadline - now(), 0) ->
        # Once the guest has let the request go, it sends nothing more for it.
        :ok = GenServer.call(pid, {:abandon, id}, :infinity)
        flush(pid, id)
        {{:error, "timeout", "the guest did not answer"}, acc}
    end
  end

  defp flush(pid, id) do
    receive do
      {:forge_guest, ^pid, ^id, _late} -> flush(pid, id)
    after
      0 -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp unavailable, do: {:error, "unavailable", "the guest is not available"}

  @impl true
  def init(opts) do
    executor = Keyword.fetch!(opts, :executor)
    args = Keyword.get_lazy(opts, :args, fn -> ["--root", Keyword.fetch!(opts, :root)] end)
    token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    unset = for {name, _value} <- System.get_env(), do: {to_charlist(name), false}

    given =
      for {name, value} <- Keyword.get(opts, :env, []),
          do: {to_charlist(name), to_charlist(value)}

    {secret, first} =
      case Keyword.get(opts, :token_by, :env) do
        :env -> {[{~c"FORGE_EXECUTOR_TOKEN", to_charlist(token)}], []}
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
         :ok <- greet(port, token, first) do
      # `started` holds the job of each caller of `job_start` that may still be on its way.
      {:ok, %{port: port, next: 1, pending: %{}, started: %{}}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp open(executor, options) do
    {:ok, Port.open({:spawn_executable, executor}, options)}
  rescue
    error in ErlangError -> {:error, {:executor, error.original}}
  end

  defp greet(port, token, first) do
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
      @greet_within -> {:error, :greeting_timeout}
    end
  end

  @impl true
  def handle_call({:request, op, fields}, {caller, _tag}, state) do
    id = "r#{state.next}"

    case frame(Map.merge(fields, %{"id" => id, "op" => op})) do
      {:ok, frame} ->
        command(state, frame)
        monitor = Process.monitor(caller)
        # Whose job a `job_start` makes, which ending it has to say.
        entry = %{caller: caller, monitor: monitor, seq: 0, op: op, owner: fields["owner"]}
        state = %{state | next: state.next + 1, pending: Map.put(state.pending, id, entry)}
        {:reply, {:ok, id}, state}

      refused ->
        {:reply, refused, state}
    end
  end

  def handle_call({:abandon, id}, _from, state), do: {:reply, :ok, abandon(state, id)}

  def handle_call({:interrupt, id}, _from, state) do
    state = if is_map_key(state.pending, id), do: kill(state, id), else: state
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({port, {:data, frame}}, %{port: port} = state) do
    case JSON.decode(frame) do
      {:ok, %{"id" => id, "type" => "final"} = final} ->
        {:noreply, finish(state, id, final)}

      {:ok, %{"id" => id, "type" => name, "seq" => seq, "data_b64" => data}}
      when name in ["stdout", "stderr"] and is_binary(data) ->
        output(state, id, name, seq, Base.decode64(data))

      _other ->
        {:stop, :protocol, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: {:stop, {:executor_exit, status}, state}

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state)
      when is_map_key(state.started, monitor) do
    {{job, owner}, started} = Map.pop(state.started, monitor)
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

  def handle_info(_message, state), do: {:noreply, state}

  # The frames of one request are numbered from 1. One that is missing or cannot be read means
  # that what the guest says can no longer be trusted.
  defp output(state, id, name, seq, decoded) do
    case {state.pending[id], decoded} do
      # A request that nobody waits for any more.
      {nil, _decoded} ->
        {:noreply, state}

      {%{seq: last} = entry, {:ok, bytes}} when seq == last + 1 ->
        send(entry.caller, {:forge_guest, self(), id, {:output, name, bytes}})
        {:noreply, put_in(state.pending[id].seq, seq)}

      _broken ->
        {:stop, :protocol, state}
    end
  end

  defp finish(state, id, final) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      # A job that was started for a caller that had gone: nobody will learn its id.
      {%{caller: nil} = entry, pending} ->
        case outcome(final) do
          {:ok, %{"job" => job}} -> end_job(%{state | pending: pending}, job, entry.owner)
          _not_started -> %{state | pending: pending}
        end

      {entry, pending} ->
        answer = outcome(final)
        send(entry.caller, {:forge_guest, self(), id, {:final, answer}})
        answered(%{state | pending: pending}, entry, answer)
    end
  end

  # A caller that has its job's id still has to hand it on. It is watched until it ends: one that
  # is killed or crashes, before or after this answer, has not, and its job is ended.
  defp answered(state, %{op: "job_start"} = entry, {:ok, %{"job" => job}}),
    do: %{state | started: Map.put(state.started, entry.monitor, {job, entry.owner})}

  defp answered(state, entry, _answer) do
    Process.demonitor(entry.monitor, [:flush])
    state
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
        state

      %{caller: nil} ->
        state

      %{op: "job_start"} = entry ->
        Process.demonitor(entry.monitor, [:flush])
        state = put_in(state.pending[id], %{entry | caller: nil, monitor: nil})
        kill(state, id)

      entry ->
        Process.demonitor(entry.monitor, [:flush])
        kill(%{state | pending: Map.delete(state.pending, id)}, id)
    end
  end

  # The answer to the kill itself has an id that nothing waits for.
  defp kill(state, target) do
    {:ok, frame} = frame(%{"id" => "k#{state.next}", "op" => "kill", "target" => target})
    command(state, frame)
    %{state | next: state.next + 1}
  end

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
