# Origin: wanda
defmodule Wanda.Bridge.Server do
  @moduledoc """
  A bridge on a Unix socket, for the connector that faces the network (connector/README.md).

  Each frame is a 4-byte big-endian length and a JSON object. A connection is first told
  `{"type": "ready", "v": 1, "access": ..., "tools": [...]}`, and then asks:

      {"id": 1, "op": "call", "name": "read", "args": {...}}
      {"id": 2, "op": "cancel", "target": 1}
      {"id": 3, "op": "status"}

  Every request with an `id` gets one answer with that `id`, in the order the answers are ready. A
  connection that closes cancels its calls.

  Options: `bridge` (the name of a `Wanda.Bridge`), `access`, and the socket: `fd`, one that is
  listened on already and handed to this system, or `path`, one to make and listen on.
  """

  use GenServer

  alias Wanda.Bridge

  @version 1
  @max_frame 8_388_608
  @declared ~w(name class description parameters)

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, socket, path} <- socket(Keyword.get(opts, :fd), opts) do
      hello = %{
        type: "ready",
        v: @version,
        access: Atom.to_string(Keyword.fetch!(opts, :access)),
        tools: Enum.map(Bridge.tools(opts[:access]), &Map.take(&1, @declared))
      }

      bridge = Keyword.fetch!(opts, :bridge)
      acceptor = spawn_link(fn -> accept(socket, bridge, hello) end)
      {:ok, %{socket: socket, path: path, acceptor: acceptor}}
    else
      {:error, reason} -> {:stop, {:socket, reason}}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state),
    do: {:stop, {:acceptor, reason}, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.socket)
    # A socket that was handed over is not this system's to remove.
    if state.path, do: File.rm(state.path)
  end

  # Gives the listening socket, and the path that was made for it, if one was.
  defp socket(nil, opts) do
    path = Keyword.fetch!(opts, :path)

    with :ok <- unused(path),
         {:ok, socket} <- listen(ifaddr: {:local, path}),
         # Only the owner and the group of the socket's directory may connect.
         :ok <- File.chmod(path, 0o660),
         do: {:ok, socket, path}
  end

  defp socket(fd, _opts) do
    with {:ok, socket} <- listen([:local, fd: fd]), do: {:ok, socket, nil}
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

  defp accept(socket, bridge, hello) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        connection =
          spawn(fn ->
            receive do
              :yours -> serve(client, bridge, hello)
            end
          end)

        :ok = :gen_tcp.controlling_process(client, connection)
        send(connection, :yours)
        accept(socket, bridge, hello)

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
    reply(socket, Map.put(answer, "id", id))
    %{state | requests: requests, calls: Map.delete(state.calls, id)}
  end

  defp answered({{:error, _down}, id, requests}, socket, state) do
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
      requests = Bridge.send_call(state.bridge, ref, name, args, id, state.requests)
      %{state | requests: requests, calls: Map.put(state.calls, id, ref)}
    else
      refuse(socket, id, "a call needs a name and an id of its own")
      state
    end
  end

  defp request({:ok, %{"id" => id, "op" => "cancel", "target" => target}}, socket, state)
       when is_integer(id) do
    with %{^target => ref} <- state.calls, do: Bridge.cancel(state.bridge, ref)
    reply(socket, %{"id" => id, "ok" => true})
    state
  end

  defp request({:ok, %{"id" => id, "op" => "status"}}, socket, state) when is_integer(id) do
    reply(socket, %{"id" => id, "ok" => true, "content" => Bridge.status(state.bridge)})
    state
  end

  defp request({:ok, %{"id" => id}}, socket, state) when is_integer(id) do
    refuse(socket, id, "not a request that this bridge knows")
    state
  end

  # A frame with no id cannot be answered, and a peer that sends one cannot be followed.
  defp request(_unreadable, socket, state) do
    :gen_tcp.shutdown(socket, :read_write)
    state
  end

  defp refuse(socket, id, why),
    do: reply(socket, %{"id" => id, "ok" => false, "status" => "not_executed", "content" => why})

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
      "status" => message["status"] || "failed",
      "content" => why
    })
  end

  defp cancel_all(state),
    do: Enum.each(state.calls, fn {_id, ref} -> Bridge.cancel(state.bridge, ref) end)
end
