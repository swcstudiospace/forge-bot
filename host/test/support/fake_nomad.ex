# Origin: wanda
defmodule Wanda.FakeNomad do
  @moduledoc """
  Stands in for Nomad in tests: a server that answers the calls of its API (`start/3`), and a
  `nomad` program (`cli/3`) whose `alloc exec` runs the executor on a tree of its allocation.
  """

  # The name that `Wanda.Nomad` asks of a server's certificate, as the extension that holds it.
  @san {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"server.global.nomad"]}

  @doc """
  Serves one namespace and job to who has `token`, and keeps in the returned `Agent` what was
  dispatched. Allocations have their directories under `dir`.

  Options: `namespace` ("wanda"), `job` ("wanda-guest") and `tls`, which serves HTTPS and returns as
  a third element the files that reach it: `cacert`, `cert` and `key`, written under `dir`. The
  client's certificate is not asked for.
  """
  def start(dir, token, opts \\ []) do
    {:ok, state} = Agent.start_link(fn -> %{jobs: [], dispatched: []} end)

    server = %{
      state: state,
      dir: dir,
      token: token,
      namespace: Keyword.get(opts, :namespace, "wanda"),
      job: Keyword.get(opts, :job, "wanda-guest")
    }

    if Keyword.get(opts, :tls, false) do
      {:ok, _apps} = Application.ensure_all_started(:ssl)
      {options, files} = certificates(dir)
      {:ok, listen} = :ssl.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}] ++ options)
      {:ok, {_ip, port}} = :ssl.sockname(listen)
      spawn_link(fn -> accept(Map.put(server, :transport, :ssl), listen) end)
      {"https://127.0.0.1:#{port}", state, files}
    else
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      spawn_link(fn -> accept(Map.put(server, :transport, :gen_tcp), listen) end)
      {"http://127.0.0.1:#{port}", state}
    end
  end

  @doc """
  Writes the `nomad` program under `dir` and returns its path. It notes each run in `dir/calls`.
  An attachment runs `executor` on the allocation's directory, or on `root` when that is given.
  """
  def cli(dir, executor, opts \\ []) do
    path = Path.join(dir, "nomad")

    root =
      case Keyword.get(opts, :root) do
        nil -> "'#{dir}'/\"$allocation\""
        root -> "'#{root}'"
      end

    File.write!(path, """
    #!/bin/sh
    export PATH=/usr/bin:/bin
    echo "$NOMAD_ADDR $NOMAD_TOKEN $*" >> '#{dir}/calls'
    while [ "$1" != wanda-executor ]; do allocation=$1; shift; done
    [ ! -e '#{dir}'/"$allocation".ended ] || exit 1
    case " $* " in
    *" --end "*) : > '#{dir}'/"$allocation".ended; exit 137 ;;
    *" --wipe "*) exec find '#{dir}'/"$allocation" -mindepth 1 -delete ;;
    esac
    [ ! -e '#{dir}/mute' ] || exit 1
    exec '#{executor}' --token-frame --root #{root}
    """)

    File.chmod!(path, 0o700)
    path
  end

  # An authority with a server certificate and one for the client, the latter as files.
  defp certificates(dir) do
    spec = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = fn peer -> %{root: spec, intermediates: [], peer: peer} end

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: chain.([extensions: [@san]] ++ spec),
        client_chain: chain.(spec)
      })

    {type, key} = client[:key]

    files = %{
      cacert: pem(dir, "ca.pem", for(der <- client[:cacerts], do: {:Certificate, der})),
      cert: pem(dir, "client.pem", [{:Certificate, client[:cert]}]),
      key: pem(dir, "client-key.pem", [{type, key}])
    }

    {[cert: server[:cert], key: server[:key]], files}
  end

  defp pem(dir, name, entries) do
    path = Path.join(dir, name)
    entries = for {type, der} <- entries, do: {type, der, :not_encrypted}
    File.write!(path, :public_key.pem_encode(entries))
    path
  end

  defp accept(%{transport: :gen_tcp} = server, listen) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        serve(socket, server)
        accept(server, listen)

      {:error, :closed} ->
        :ok
    end
  end

  defp accept(%{transport: :ssl} = server, listen) do
    case :ssl.transport_accept(listen) do
      {:ok, pending} ->
        # A client that does not trust the certificate ends its own handshake.
        with {:ok, socket} <- :ssl.handshake(pending, 5_000), do: serve(socket, server)
        accept(server, listen)

      {:error, :closed} ->
        :ok
    end
  end

  defp setopts(%{transport: :gen_tcp}, socket, opts), do: :inet.setopts(socket, opts)
  defp setopts(%{transport: :ssl}, socket, opts), do: :ssl.setopts(socket, opts)

  defp serve(socket, %{transport: transport} = server) do
    :ok = setopts(server, socket, packet: :http_bin)
    {:ok, {:http_request, method, {:abs_path, path}, _}} = transport.recv(socket, 0, 5_000)
    headers = headers(socket, server, %{})
    :ok = setopts(server, socket, packet: :raw)

    body =
      case String.to_integer(Map.get(headers, "content-length", "0")) do
        0 -> ""
        length -> elem(transport.recv(socket, length, 5_000), 1)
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

    transport.send(socket, [
      "HTTP/1.1 #{status} x\r\ncontent-length: #{byte_size(text)}\r\n",
      "content-type: application/json\r\nconnection: close\r\n\r\n",
      text
    ])

    transport.close(socket)
  end

  defp headers(socket, %{transport: transport} = server, seen) do
    case transport.recv(socket, 0, 5_000) do
      {:ok, {:http_header, _, name, _, value}} ->
        seen = Map.put(seen, String.downcase(to_string(name)), value)
        headers(socket, server, seen)

      {:ok, :http_eoh} ->
        seen
    end
  end

  # A namespace whose every answer has a shape that no call expects.
  defp route(_, _, %{"namespace" => "odd"}, _, _), do: {200, %{}}

  defp route(
         method,
         path,
         %{"namespace" => namespace} = query,
         body,
         %{namespace: namespace} = s
       ),
       do: answer(method, path, query, body, s)

  defp route(_, _, _, _, _), do: {404, "no such namespace"}

  defp answer(:GET, ["v1", "jobs"], %{"prefix" => prefix}, _, server) do
    jobs = Agent.get(server.state, & &1.jobs)

    {200,
     for {job, at} <- Enum.with_index(jobs), String.starts_with?(job.id, prefix) do
       %{"ID" => job.id, "Status" => "running", "SubmitTime" => at}
     end}
  end

  defp answer(:GET, ["v1", "job", id, "allocations"], _, _, server) do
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

  defp answer(:POST, ["v1", "job", job, "dispatch"], query, body, %{job: job} = server) do
    %{"Meta" => meta, "IdPrefixTemplate" => key} = JSON.decode!(body)
    allocation = "alloc-#{System.unique_integer([:positive])}"
    id = "#{job}/dispatch-#{key}-#{allocation}"
    File.mkdir_p!(Path.join(server.dir, allocation))
    sent = %{meta: meta, once: query["idempotency_token"]}

    # A fake guest: guests_live_test.exs runs the real executor, process list and wipe.
    Agent.update(server.state, &record(&1, %{id: id, allocation: allocation}, sent))

    {200, %{"DispatchedJobID" => id}}
  end

  defp answer(_, _, _, _, _), do: {404, "no such path"}

  defp record(state, job, sent),
    do: %{state | jobs: state.jobs ++ [job], dispatched: state.dispatched ++ [sent]}
end
