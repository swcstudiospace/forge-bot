# Origin: forge
defmodule Forge.Guest do
  @moduledoc """
  The host's end of one executor, which serves one work tree (docs/EXECUTOR.md).

  It starts the executor as a child process with an empty environment and a token made for that
  start. That is a stand-in for a guest machine: it keeps file requests inside the tree, and keeps
  nothing else in, so a command can do whatever the host's user can.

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

  @doc "Options: `executor` (the binary), `root` (the work tree) and optionally `name`."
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
  long to wait for the answer before giving up and killing the request.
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
              wait = %{pid: pid, id: id, monitor: monitor, deadline: deadline}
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

  defp await(%{pid: pid, id: id, monitor: monitor} = wait, acc, fun) do
    receive do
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
    root = Keyword.fetch!(opts, :root)
    token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    unset = for {name, _value} <- System.get_env(), do: {to_charlist(name), false}

    # Standard error is not part of the port: what the executor logs goes to the host's own.
    options = [
      :binary,
      :exit_status,
      :use_stdio,
      packet: 4,
      args: ["--root", root],
      env: unset ++ [{~c"FORGE_EXECUTOR_TOKEN", to_charlist(token)}]
    ]

    with {:ok, port} <- open(executor, options),
         :ok <- greet(port, token) do
      {:ok, %{port: port, next: 1, pending: %{}}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp open(executor, options) do
    {:ok, Port.open({:spawn_executable, executor}, options)}
  rescue
    error in ErlangError -> {:error, {:executor, error.original}}
  end

  defp greet(port, token) do
    true = Port.command(port, JSON.encode!(%{type: "hello", v: @version, token: token}))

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
        entry = %{caller: caller, monitor: Process.monitor(caller)}
        state = %{state | next: state.next + 1, pending: Map.put(state.pending, id, entry)}
        {:reply, {:ok, id}, state}

      refused ->
        {:reply, refused, state}
    end
  end

  def handle_call({:abandon, id}, _from, state), do: {:reply, :ok, abandon(state, id)}

  @impl true
  def handle_info({port, {:data, frame}}, %{port: port} = state) do
    case JSON.decode(frame) do
      {:ok, %{"id" => id, "type" => "final"} = final} ->
        {:noreply, finish(state, id, final)}

      {:ok, %{"id" => id, "type" => name, "data_b64" => data}}
      when name in ["stdout", "stderr"] and is_binary(data) ->
        with %{caller: caller} <- state.pending[id],
             {:ok, bytes} <- Base.decode64(data),
             do: send(caller, {:forge_guest, self(), id, {:output, name, bytes}})

        {:noreply, state}

      _other ->
        {:stop, :protocol, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: {:stop, {:executor_exit, status}, state}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.pending, fn {_id, entry} -> entry.monitor == monitor end) do
      {id, _entry} -> {:noreply, abandon(state, id)}
      nil -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp finish(state, id, final) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {entry, pending} ->
        Process.demonitor(entry.monitor, [:flush])
        send(entry.caller, {:forge_guest, self(), id, {:final, outcome(final)}})
        %{state | pending: pending}
    end
  end

  defp outcome(%{"ok" => true, "result" => result}), do: {:ok, result}

  defp outcome(%{"error" => %{"code" => code, "message" => message}}),
    do: {:error, code, message}

  defp outcome(_final), do: {:error, "internal", "an answer that cannot be read"}

  # Nobody waits for the request any more: what it runs is stopped and its answer is dropped.
  defp abandon(state, id) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {entry, pending} ->
        Process.demonitor(entry.monitor, [:flush])
        kill(%{state | pending: pending}, id)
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
