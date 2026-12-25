# Origin: wanda
defmodule Wanda.Nomad do
  @moduledoc """
  The few calls of Nomad's HTTP API that make and find a session's guest (docs/GUESTS.md). A guest
  is ended from inside it, so none here stops anything.

  The API is Nomad's on this machine, spoken over TLS with a certificate on both sides: the host
  takes an answer only from the server its authority signed, and only then sends its token.
  """

  @enforce_keys [:address, :token]
  defstruct [:address, :token, :cacert, :cert, :key, namespace: "wanda", job: "wanda-guest"]

  @type t :: %__MODULE__{
          address: String.t(),
          token: String.t(),
          cacert: String.t() | nil,
          cert: String.t() | nil,
          key: String.t() | nil,
          namespace: String.t(),
          job: String.t()
        }

  # Addresses and no names, since what a name stands for is not for this module to say.
  @local ["127.0.0.1", "::1"]
  # The name in the certificate of a Nomad server.
  @server ~c"server.global.nomad"

  @doc """
  Options: `token`; `cacert`, `cert` and `key`, the files that `nomad tls` makes; and optionally
  `address` (`https://127.0.0.1:4646`), `namespace`, `job`. `plaintext: true` speaks plain HTTP,
  which gives the token to whatever answers: it is for a Nomad that stands in for one in tests.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    {plaintext, opts} = Keyword.pop(opts, :plaintext, false)
    scheme = if plaintext, do: "http", else: "https"
    opts = Keyword.put_new(opts, :address, "#{scheme}://127.0.0.1:4646")

    case URI.parse(Keyword.fetch!(opts, :address)) do
      %URI{scheme: ^scheme, host: host, userinfo: nil, path: nil, query: nil, fragment: nil}
      when host in @local ->
        :ok

      _other ->
        raise ArgumentError, "Nomad's address is not an #{scheme} address of this machine"
    end

    unless plaintext or Enum.all?([:cacert, :cert, :key], &is_binary(opts[&1])),
      do: raise(ArgumentError, "Nomad is reached with `cacert`, `cert` and `key`")

    {:ok, _apps} = Application.ensure_all_started(:inets)
    {:ok, _apps} = Application.ensure_all_started(:ssl)
    struct!(__MODULE__, opts)
  end

  @doc "What the `nomad` program is given to reach the same Nomad."
  @spec environment(t()) :: [{String.t(), String.t()}]
  def environment(nomad) do
    for {name, value} <- [
          {"NOMAD_ADDR", nomad.address},
          {"NOMAD_TOKEN", nomad.token},
          {"NOMAD_CACERT", nomad.cacert},
          {"NOMAD_CLIENT_CERT", nomad.cert},
          {"NOMAD_CLIENT_KEY", nomad.key}
        ],
        value != nil,
        do: {name, value}
  end

  @doc "The dispatched jobs of `key` that have not ended, newest first."
  @spec jobs(t(), String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def jobs(nomad, key) do
    prefix = "#{nomad.job}/dispatch-#{key}-"

    with {:ok, jobs} when is_list(jobs) <- call(nomad, :get, "/v1/jobs", [{"prefix", prefix}]) do
      live =
        for(%{"ID" => id, "Status" => status} = job <- jobs, status != "dead", do: {job, id})
        |> Enum.sort_by(fn {job, _id} -> job["SubmitTime"] end, :desc)

      {:ok, Enum.map(live, &elem(&1, 1))}
    else
      other -> unread(other)
    end
  end

  @doc "The allocations of a job: whether each has ended, and whether its task runs."
  @spec allocations(t(), String.t()) ::
          {:ok, [%{id: String.t(), ended: boolean(), running: boolean()}]} | {:error, String.t()}
  def allocations(nomad, job) do
    path = "/v1/job/#{URI.encode_www_form(job)}/allocations"

    with {:ok, allocations} when is_list(allocations) <- call(nomad, :get, path, []) do
      {:ok, Enum.map(allocations, &allocation/1)}
    else
      other -> unread(other)
    end
  end

  @doc """
  Dispatches the guest job with `meta`. The job's id begins with `key`. Asking again with the same
  `once` makes no second job.
  """
  @spec dispatch(t(), String.t(), map(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def dispatch(nomad, key, meta, once) do
    path = "/v1/job/#{URI.encode_www_form(nomad.job)}/dispatch"
    body = %{"Meta" => meta, "IdPrefixTemplate" => key}

    # Nomad takes the idempotency token of a write from the query, not from the body
    # (`parseWriteRequest` in its command/agent/http.go).
    with {:ok, %{"DispatchedJobID" => id}} when is_binary(id) <-
           call(nomad, :post, path, [{"idempotency_token", once}], body) do
      {:ok, id}
    else
      other -> unread(other)
    end
  end

  defp allocation(%{"ID" => id, "ClientStatus" => client, "DesiredStatus" => desired} = it) do
    ended = client in ["complete", "failed", "lost"] or desired != "run"
    tasks = Map.values(it["TaskStates"] || %{})

    %{
      id: id,
      ended: ended,
      running:
        not ended and client == "running" and tasks != [] and
          Enum.all?(tasks, &(&1["State"] == "running"))
    }
  end

  defp secured(%{cacert: nil}), do: []

  defp secured(nomad) do
    [
      ssl: [
        verify: :verify_peer,
        cacertfile: nomad.cacert,
        certfile: nomad.cert,
        keyfile: nomad.key,
        server_name_indication: @server
      ]
    ]
  end

  # What a `with` did not match is the call's own error, or an answer of another shape.
  defp unread({:error, _message} = error), do: error
  defp unread(_answer), do: {:error, "Nomad's answer cannot be read"}

  defp call(nomad, method, path, query, body \\ nil) do
    query = URI.encode_query([{"namespace", nomad.namespace} | query])
    url = String.to_charlist("#{nomad.address}#{path}?#{query}")
    headers = [{~c"x-nomad-token", String.to_charlist(nomad.token)}]

    request =
      if method == :get,
        do: {url, headers},
        else: {url, headers, ~c"application/json", JSON.encode!(body)}

    options =
      [timeout: 10_000, connect_timeout: 2_000, autoredirect: false] ++ secured(nomad)

    case :httpc.request(method, request, options, body_format: :binary) do
      {:ok, {{_version, 200, _reason}, _headers, answer}} ->
        with {:error, _reason} <- JSON.decode(answer),
             do: {:error, "Nomad's answer cannot be read"}

      {:ok, {{_version, status, _reason}, _headers, answer}} ->
        {:error, "Nomad answered #{status}: #{String.slice(answer, 0, 200)}"}

      {:error, _reason} ->
        {:error, "Nomad cannot be reached"}
    end
  end
end
