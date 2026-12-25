# Origin: wanda
defmodule Wanda.GuestsTest do
  @moduledoc """
  A guest for each session, with the real executor. Nomad is a stand-in that answers the calls of
  its API, and `nomad alloc exec` a script that runs the executor on a tree of its allocation.
  """
  use ExUnit.Case, async: true

  alias Wanda.Executor.Guest, as: Tools
  alias Wanda.{Guests, Nomad}

  defmodule FakeNomad do
    @moduledoc false
    def start(dir, token) do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      {:ok, state} = Agent.start_link(fn -> %{jobs: [], dispatched: []} end)
      server = %{listen: listen, state: state, dir: dir, token: token}
      spawn_link(fn -> accept(server) end)
      {"http://127.0.0.1:#{port}", state}
    end

    defp accept(server) do
      case :gen_tcp.accept(server.listen) do
        {:ok, socket} ->
          serve(socket, server)
          accept(server)

        {:error, :closed} ->
          :ok
      end
    end

    defp serve(socket, server) do
      :ok = :inet.setopts(socket, packet: :http_bin)
      {:ok, {:http_request, method, {:abs_path, path}, _}} = :gen_tcp.recv(socket, 0, 5_000)
      headers = headers(socket, %{})
      :ok = :inet.setopts(socket, packet: :raw)

      body =
        case String.to_integer(Map.get(headers, "content-length", "0")) do
          0 -> ""
          length -> elem(:gen_tcp.recv(socket, length, 5_000), 1)
        end

      %URI{path: path, query: query} = URI.parse(path)

      {status, answer} =
        if headers["x-nomad-token"] == server.token,
          do:
            route(
              method,
              String.split(path, "/", trim: true),
              URI.decode_query(query),
              body,
              server
            ),
          else: {403, "Permission denied"}

      text = if status == 200, do: JSON.encode!(answer), else: answer

      :gen_tcp.send(socket, [
        "HTTP/1.1 #{status} x\r\ncontent-length: #{byte_size(text)}\r\n",
        "content-type: application/json\r\nconnection: close\r\n\r\n",
        text
      ])

      :gen_tcp.close(socket)
    end

    defp headers(socket, seen) do
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, {:http_header, _, name, _, value}} ->
          headers(socket, Map.put(seen, String.downcase(to_string(name)), value))

        {:ok, :http_eoh} ->
          seen
      end
    end

    # A namespace whose every answer has a shape that no call expects.
    defp route(_, _, %{"namespace" => "odd"}, _, _), do: {200, %{}}

    defp route(:GET, ["v1", "jobs"], %{"namespace" => "wanda", "prefix" => prefix}, _, server) do
      jobs = Agent.get(server.state, & &1.jobs)

      {200,
       for {job, at} <- Enum.with_index(jobs), String.starts_with?(job.id, prefix) do
         %{"ID" => job.id, "Status" => "running", "SubmitTime" => at}
       end}
    end

    defp route(:GET, ["v1", "job", id, "allocations"], _, _, server) do
      job =
        Agent.get(server.state, fn s -> Enum.find(s.jobs, &(&1.id == URI.decode_www_form(id))) end)

      ended = File.exists?(Path.join(server.dir, job.allocation <> ".ended"))
      client = if ended, do: "complete", else: "running"

      {200,
       [
         %{
           "ID" => job.allocation,
           "ClientStatus" => client,
           "DesiredStatus" => "run",
           "TaskStates" => %{"guest" => %{"State" => if(ended, do: "dead", else: "running")}}
         }
       ]}
    end

    defp route(:POST, ["v1", "job", "wanda-guest", "dispatch"], query, body, server) do
      %{"Meta" => meta, "IdPrefixTemplate" => key} = JSON.decode!(body)
      allocation = "alloc-#{System.unique_integer([:positive])}"
      id = "wanda-guest/dispatch-#{key}-#{allocation}"
      File.mkdir_p!(Path.join(server.dir, allocation))
      sent = %{meta: meta, once: query["idempotency_token"]}

      # A fake guest: guests_live_test.exs runs the real executor, process list and wipe.
      Agent.update(server.state, &record(&1, %{id: id, allocation: allocation}, sent))

      {200, %{"DispatchedJobID" => id}}
    end

    defp route(_, _, _, _, _), do: {404, "no such path"}

    defp record(state, job, sent),
      do: %{state | jobs: state.jobs ++ [job], dispatched: state.dispatched ++ [sent]}
  end

  setup context do
    base =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "guests-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    token = "secret-#{System.unique_integer([:positive])}"
    {address, nomad} = FakeNomad.start(base, token)
    cli = Path.join(base, "nomad")

    File.write!(cli, """
    #!/bin/sh
    export PATH=/usr/bin:/bin
    echo "$NOMAD_ADDR $NOMAD_TOKEN $*" >> '#{base}/calls'
    while [ "$1" != wanda-executor ]; do allocation=$1; shift; done
    [ ! -e '#{base}'/"$allocation".ended ] || exit 1
    case " $* " in
    *" --end "*) : > '#{base}'/"$allocation".ended; exit 137 ;;
    *" --wipe "*) exec find '#{base}'/"$allocation" -mindepth 1 -delete ;;
    esac
    [ ! -e '#{base}/mute' ] || exit 1
    exec '#{Path.expand("guest/wanda-executor")}' --token-frame --root '#{base}'/"$allocation"
    """)

    File.chmod!(cli, 0o700)
    name = Module.concat(__MODULE__, "Pool#{System.unique_integer([:positive])}")

    options = [
      name: name,
      kernel: context[:kernel] || "asterinas",
      cli: cli,
      nomad: [address: address, token: token, plaintext: true]
    ]

    start_supervised!({Guests, options}, id: :pool)
    %{base: base, token: token, nomad: nomad, pool: name, options: options, address: address}
  end

  defp run(context, session, name, args) do
    call = %{
      id: "c#{System.unique_integer([:positive])}",
      session: session,
      name: name,
      args: args
    }

    Tools.run(call, fn _output -> :ok end, guests: context.pool)
  end

  defp shell(context, session, command) do
    {:ok, result} = run(context, session, "shell", %{"command" => command})
    result["stdout"]
  end

  defp dispatched(context), do: Agent.get(context.nomad, & &1.dispatched)

  defp calls(context), do: context.base |> Path.join("calls") |> File.read!()

  test "each session has a guest of its own", context do
    {:ok, _} = run(context, "a", "write", %{"path" => "mine.txt", "content" => "a\n"})
    assert shell(context, "a", "cat mine.txt") == "a\n"
    assert shell(context, "b", "ls -A") == ""
    assert [first, second] = dispatched(context)
    assert first.meta == %{"kernel" => "asterinas", "session" => Guests.key("a")}
    assert second.meta["session"] == Guests.key("b")
    assert first.once != second.once
  end

  test "the attachment gets Nomad's address and token, and first clears the guest", context do
    assert shell(context, "a", "echo ok") == "ok\n"

    assert calls(context) =~
             "#{context.address} #{context.token} alloc exec -namespace wanda -i -t=false -e none" <>
               " -task guest alloc-"

    assert calls(context) =~ "wanda-executor --token-frame --sole --root /alloc/data"
    refute shell(context, "a", "env") =~ context.token
  end

  @tag kernel: "linux"
  test "the guest kernel is what the pool is configured with", context do
    shell(context, "a", "true")
    assert [%{meta: %{"kernel" => "linux"}}] = dispatched(context)
  end

  test "a guest outlives the pool that attached to it", context do
    shell(context, "a", "echo kept > kept.txt")
    stop_supervised!(:pool)
    start_supervised!({Guests, context.options}, id: :pool)
    assert shell(context, "a", "cat kept.txt") == "kept\n"
    assert [_only] = dispatched(context)
  end

  test "an attachment that ends is made again to the same guest", context do
    shell(context, "a", "echo kept > kept.txt")
    {:ok, guest} = Guests.ensure(context.pool, "a")
    monitor = Process.monitor(guest)
    Process.exit(guest, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^guest, _reason}
    assert shell(context, "a", "cat kept.txt") == "kept\n"
    assert [_only] = dispatched(context)
  end

  test "discarding empties the tree and ends the guest", context do
    shell(context, "a", "echo gone > gone.txt")
    [tree] = Path.wildcard(Path.join(context.base, "alloc-*/"))
    assert Guests.discard(context.pool, "a") == :ok
    assert File.ls!(tree) == []
    assert File.exists?(tree <> ".ended")
    assert Guests.discard(context.pool, "a") == :ok
    assert [_only] = dispatched(context)
    assert shell(context, "a", "ls -A") == ""
    assert [_first, _second] = dispatched(context)
  end

  test "a guest whose executor will not answer can still be discarded", context do
    shell(context, "a", "echo gone > gone.txt")
    [tree] = Path.wildcard(Path.join(context.base, "alloc-*/"))
    stop_supervised!(:pool)
    start_supervised!({Guests, context.options}, id: :pool)
    File.write!(Path.join(context.base, "mute"), "")
    assert Guests.discard(context.pool, "a") == :ok
    assert File.ls!(tree) == []
    assert File.exists?(tree <> ".ended")
  end

  test "a guest that has ended by itself is left alone by a discard", context do
    shell(context, "a", "echo kept > kept.txt")
    [tree] = Path.wildcard(Path.join(context.base, "alloc-*/"))
    File.write!(tree <> ".ended", "")
    assert Guests.discard(context.pool, "a") == :ok
    assert File.ls!(tree) == ["kept.txt"]
  end

  test "discarding a session that has no guest makes none", context do
    assert Guests.discard(context.pool, "never") == :ok
    assert dispatched(context) == []
  end

  test "a call without a session is given no guest", context do
    call = %{id: "c", name: "shell", args: %{"command" => "true"}}
    assert {:error, message} = Tools.run(call, fn _ -> :ok end, guests: context.pool)
    assert message =~ "no guest"
    assert {:error, _no_guest} = run(context, nil, "shell", %{"command" => "true"})
    assert run(context, "a", "dance", %{}) == {:error, "there is no such tool"}
    bare = %{id: "c", session: "a", name: "shell"}

    assert Tools.run(bare, fn _ -> :ok end, guests: context.pool) ==
             {:error, "there is no such tool"}

    assert dispatched(context) == []
  end

  test "what Nomad refuses is said to the call", context do
    options =
      context.options
      |> Keyword.put(:name, Module.concat(context.pool, "Refused"))
      |> put_in([:nomad, :token], "wrong")

    start_supervised!({Guests, options}, id: :refused)

    assert {:error, message} =
             Guests.ensure(options[:name], "a")

    assert message =~ "403"
    assert dispatched(context) == []
  end

  test "a pool that is not running is an error, not a crash", context do
    absent = Module.concat(context.pool, "Absent")
    assert Guests.ensure(absent, "a") == {:error, "the guest is not available"}
    assert Guests.discard(absent, "a") == {:error, "the guest is not available"}
  end

  test "an answer of another shape cannot be read", context do
    nomad =
      Nomad.new(address: context.address, token: context.token, namespace: "odd", plaintext: true)

    unreadable = {:error, "Nomad's answer cannot be read"}
    assert Nomad.jobs(nomad, "k") == unreadable
    assert Nomad.allocations(nomad, "j") == unreadable
    assert Nomad.dispatch(nomad, "k", %{}, "once") == unreadable
  end

  test "a session is named in Nomad by a plain word" do
    assert Guests.key("../a b/c") =~ ~r/^s[0-9a-f]{32}$/
    assert Guests.key("a") == Guests.key("a")
    refute Guests.key("a") == Guests.key("b")
  end

  test "the token goes to this machine only, and only over TLS" do
    files = [token: "t", cacert: "ca", cert: "cert", key: "key"]

    for address <- [
          "https://nomad.internal:4646",
          "https://localhost:4646",
          "https://user@127.0.0.1:4646",
          "http://127.0.0.1:4646"
        ] do
      assert_raise ArgumentError, fn -> Nomad.new([address: address] ++ files) end
    end

    assert_raise ArgumentError, fn -> Nomad.new(token: "t") end
    assert_raise ArgumentError, fn -> Nomad.new(token: "t", cacert: "ca", cert: "cert") end
    assert %Nomad{address: "https://127.0.0.1:4646"} = nomad = Nomad.new(files)

    assert Nomad.environment(nomad) == [
             {"NOMAD_ADDR", "https://127.0.0.1:4646"},
             {"NOMAD_TOKEN", "t"},
             {"NOMAD_CACERT", "ca"},
             {"NOMAD_CLIENT_CERT", "cert"},
             {"NOMAD_CLIENT_KEY", "key"}
           ]
  end
end
