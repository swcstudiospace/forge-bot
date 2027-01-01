# Origin: wanda
defmodule Wanda.Bridge.Server do
  @moduledoc """
  A bridge on a Unix socket, for the connector that faces the network (connector/README.md).

  Each frame is a 4-byte big-endian length and a JSON object. A connection is first told
  `{"type": "ready", "v": 2, "access": ..., "tools": [...]}`, and then asks:

      {"id": 1, "op": "call", "name": "read", "args": {...}, "call_id": "...", "task": "..."}
      {"id": 2, "op": "cancel", "target": 1}
      {"id": 3, "op": "status"}
      {"id": 4, "op": "task_create", "title": "...", "instructions": "...", "source": "..."}
      {"id": 5, "op": "task_list"}
      {"id": 6, "op": "task_get", "task": "..."}
      {"id": 7, "op": "task_take", "task": "..."}
      {"id": 8, "op": "task_report", "task": "...", "status": "done", "report": "..."}
      {"id": 9, "op": "approvals"}
      {"id": 10, "op": "approve", "approval": "...", "allow": true}

  `call_id`, `task` of a call and `source` may be left out. Every request with an `id` gets one
  answer with that `id`, in the order the answers are ready. A connection that closes cancels its
  calls that have no `call_id`.

  Options: `bridge` (the name of a `Wanda.Bridge`), `access`, and the socket: `fd`, one that is
  listened on already and handed to this system, or `path`, one to make and listen on.
  """

  use GenServer

  alias Wanda.Bridge

  @version 2
  @max_frame 8_388_608
  @declared ~w(name class description parameters)

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    case socket(Keyword.get(opts, :fd), opts) do
      {:ok, socket, path} ->
        hello = %{
          type: "ready",
          v: @version,
          access: Atom.to_string(Keyword.fetch!(opts, :access)),
          tools: Enum.map(Bridge.tools(opts[:access]), &Map.take(&1, @declared))
        }

        bridge = Keyword.fetch!(opts, :bridge)
        # One process for each connection, all of which end with this server.
        {:ok, connections} = Task.Supervisor.start_link()
        acceptor = spawn_link(fn -> accept(socket, bridge, hello, connections) end)
        {:ok, %{socket: socket, path: path, acceptor: acceptor, connections: connections}}

      {:error, reason} ->
        {:stop, {:socket, reason}}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state),
    do: {:stop, {:acceptor, reason}, state}

  def handle_info({:EXIT, pid, reason}, %{connections: pid} = state),
    do: {:stop, {:connections, reason}, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.socket)
    if Process.alive?(state.connections), do: Supervisor.stop(state.connections)
    # A socket that was handed over is not this system's to remove.
    if state.path, do: File.rm(state.path)
  end

  # Gives the listening socket, and the path that was made for it, if one was.
  defp socket(nil, opts) do
    path = Keyword.fetch!(opts, :path)
    # Made where only this user can reach it, and moved into place once its mode is set, so that
    # nobody can connect while it has the mode that the process gives by default.
    private = path <> ".new"
    made = Path.join(private, "s")

    with :ok <- unused(path),
         :ok <- private_directory(private),
         {:ok, socket} <- listen(ifaddr: {:local, made}),
         # Only the owner and the group of the socket's directory may connect.
         :ok <- File.chmod(made, 0o660),
         :ok <- File.rename(made, path),
         :ok <- File.rmdir(private),
         do: {:ok, socket, path}
  end

  defp socket(fd, _opts) do
    with {:ok, socket} <- listen([:local, fd: fd]), do: {:ok, socket, nil}
  end

  defp private_directory(directory) do
    # What a bridge that was killed may have left. Nothing else in such a directory is removed.
    _ = File.rm(Path.join(directory, "s"))
    _ = File.rmdir(directory)
    with :ok <- File.mkdir(directory), do: File.chmod(directory, 0o700)
  end

  # A socket left by a bridge that was killed is removed. Anything else at the path is not ours.
  defp unused(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      # Elixir calls a socket `:other`.
      {:ok, %File.Stat{type: :other}} -> File.rm(path)
      {:ok, _file} -> {:error, :not_a_socket}
      {:error, reason} -> {:error, reason}
    end
  end

  defp listen(address),
    do:
      :gen_tcp.listen(0, address ++ [:binary, packet: 4, packet_size: @max_frame, active: false])

  defp accept(socket, bridge, hello, connections) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        {:ok, connection} =
          Task.Supervisor.start_child(connections, fn ->
            receive do
              :yours -> serve(client, bridge, hello)
            end
          end)

        :ok = :gen_tcp.controlling_process(client, connection)
        send(connection, :yours)
        accept(socket, bridge, hello, connections)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit({:accept, reason})
    end
  end

  # One connection. Calls are sent without waiting, so that a cancel can be read meanwhile, and
  # from this one process, so that a cancel is never taken before its call.
  defp serve(socket, bridge, hello) do
    with :ok <- reply(socket, hello) do
      read(socket, %{bridge: bridge, calls: %{}, requests: :gen_server.reqids_new()})
    end
  end

  defp read(socket, state) do
    case :inet.setopts(socket, active: :once) do
      :ok -> wait(socket, state)
      {:error, _closed} -> cancel_all(state)
    end
  end

  defp wait(socket, state) do
    receive do
      {:tcp, ^socket, frame} ->
        read(socket, request(JSON.decode(frame), socket, state))

      {:tcp_closed, ^socket} ->
        cancel_all(state)

      {:tcp_error, ^socket, _reason} ->
        cancel_all(state)

      message ->
        wait(
          socket,
          answered(:gen_server.check_response(message, state.requests, true), socket, state)
        )
    end
  end

  defp answered({{:reply, answer}, id, requests}, socket, state) do
    _ = reply(socket, Map.put(answer, "id", id))
    %{state | requests: requests, calls: Map.delete(state.calls, id)}
  end

  defp answered({{:error, _down}, id, requests}, socket, state) do
    _ =
      reply(socket, %{
        "id" => id,
        "ok" => false,
        "status" => "unknown",
        "content" => "Wanda restarted, and the call may have had effects"
      })

    %{state | requests: requests, calls: Map.delete(state.calls, id)}
  end

  defp answered(_other, _socket, state), do: state

  defp request({:ok, %{"id" => id, "op" => "call", "name" => name} = message}, socket, state)
       when is_integer(id) do
    if is_binary(name) and not is_map_key(state.calls, id) do
      ref = {self(), id}
      args = Map.get(message, "args", %{})
      opts = [call_id: message["call_id"], task: message["task"]]
      requests = Bridge.send_call(state.bridge, ref, name, args, id, state.requests, opts)
      call = {ref, opts[:call_id]}
      %{state | requests: requests, calls: Map.put(state.calls, id, call)}
    else
      refuse(socket, id, "a call needs a name and an id of its own")
      state
    end
  end

  defp request({:ok, %{"id" => id, "op" => "cancel", "target" => target}}, socket, state)
       when is_integer(id) do
    case state.calls do
      %{^target => {ref, _call_id}} -> Bridge.cancel(state.bridge, ref)
      _unknown -> :ok
    end

    _ = reply(socket, %{"id" => id, "ok" => true})
    state
  end

  defp request({:ok, %{"id" => id, "op" => "status"}}, socket, state) when is_integer(id) do
    _ = reply(socket, %{"id" => id, "ok" => true, "content" => Bridge.status(state.bridge)})
    state
  end

  defp request({:ok, %{"id" => id, "op" => op} = message}, socket, state) when is_integer(id) do
    _ =
      case asked(op, state.bridge, message) do
        :unknown -> refuse(socket, id, "not a request that this bridge knows")
        answer -> reply(socket, answer(id, answer))
      end

    state
  end

  defp request({:ok, %{"id" => id}}, socket, state) when is_integer(id) do
    refuse(socket, id, "not a request that this bridge knows")
    state
  end

  # A frame with no id cannot be answered, and a peer that sends one cannot be followed.
  defp request(_unreadable, socket, state) do
    _ = :gen_tcp.shutdown(socket, :read_write)
    state
  end

  # What the requests that are answered at once ask of the bridge.
  defp asked("task_create", bridge, message),
    do: Bridge.task_create(bridge, Map.take(message, ~w(title instructions source)))

  defp asked("task_list", bridge, _message),
    do: {:ok, %{"tasks" => Bridge.task_list(bridge)}}

  defp asked("task_get", bridge, message), do: Bridge.task_get(bridge, message["task"])
  defp asked("task_take", bridge, message), do: Bridge.task_take(bridge, message["task"])

  defp asked("task_report", bridge, message),
    do: Bridge.task_report(bridge, message["task"], message["status"], message["report"])

  defp asked("approvals", bridge, _message),
    do: {:ok, %{"approvals" => Bridge.approvals(bridge)}}

  defp asked("approve", bridge, %{"approval" => approval, "allow" => allow})
       when is_binary(approval) and is_boolean(allow),
       do: Bridge.approve(bridge, approval, allow)

  defp asked("approve", _bridge, _message),
    do: {:error, "invalid", "an approval needs its id and whether to allow it"}

  defp asked(_op, _bridge, _message), do: :unknown

  defp answer(id, :ok), do: %{"id" => id, "ok" => true, "content" => nil}
  defp answer(id, {:ok, content}), do: %{"id" => id, "ok" => true, "content" => content}

  defp answer(id, {:error, status, why}),
    do: %{"id" => id, "ok" => false, "status" => status, "content" => why}

  defp refuse(socket, id, why) do
    _ = reply(socket, %{"id" => id, "ok" => false, "status" => "not_executed", "content" => why})
    :ok
  end

  # Past the first frame a failed send is ignored: the next read finds that the peer has gone.
  defp reply(socket, message), do: :gen_tcp.send(socket, encode(message))

  # A result that has no JSON form is still an answer.
  defp encode(message) do
    frame = JSON.encode_to_iodata!(message)

    if IO.iodata_length(frame) <= @max_frame,
      do: frame,
      else: unsent(message, "the result is too large to send")
  rescue
    _error -> unsent(message, "the result has no JSON form, such as a file that is not UTF-8")
  end

  defp unsent(message, why) do
    JSON.encode_to_iodata!(%{
      "id" => message["id"],
      "ok" => false,
      # A result that was fine and cannot be sent has not reached its reader.
      "status" =>
        if(message["status"] == "ok", do: "failed", else: message["status"] || "failed"),
      "content" => why
    })
  end

  # A call with an id goes on: its caller may ask for it again.
  defp cancel_all(state) do
    for {_id, {ref, nil}} <- state.calls, do: Bridge.cancel(state.bridge, ref)
    :ok
  end
end
