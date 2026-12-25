# Origin: forge
defmodule Forge.Host do
  @moduledoc """
  The sessions of one host, and the way in to them.

  Options: `name` (an atom), `root` (the directory of the sessions), `core` (from
  `Forge.Core.command/1`), `tools`, `max_model_calls`, `provider`, `executor`, `approver`,
  `questioner`, `policy` and `hooks` (each `{module, opts}`), `hook_points`, and the limits below
  with their defaults. `deadlines` gives, in milliseconds or as `:infinity`, how long the `model`,
  a `hook`, a `tool`, an `approval` and a `question` may take to answer; those that it names
  replace the defaults. `max_journal_bytes` bounds what one session keeps. Without an approver
  every call that asks is refused, without a questioner no question is answered, and without a
  policy each tool keeps the decision that it declares.
  """

  use Supervisor

  alias Forge.{Journal, Projection, Recovery, Warden}

  @defaults %{
    tools: [],
    max_model_calls: 50,
    max_journal_bytes: 268_435_456,
    deadlines: %{
      model: 600_000,
      hook: 60_000,
      tool: 1_800_000,
      approval: 86_400_000,
      question: 86_400_000
    },
    approver: {Forge.Host.Refuse, nil},
    questioner: {Forge.Host.Silent, nil},
    policy: nil,
    hooks: {nil, nil},
    hook_points: [],
    max_failures: 5,
    stable_ms: 30_000,
    backoff: {250, 30_000},
    recover_every_ms: 200,
    recover_within_ms: 86_400_000,
    tap: &__MODULE__.no_tap/3
  }

  @lanes ~w(steering aside follow_up continuation)
  @sources ~w(operator runtime)
  @id ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @max_content 1_048_576
  @wait_ms 5_000

  defmodule Refuse do
    @moduledoc "The approver when none is configured: it refuses."
    @behaviour Forge.Approver

    @impl true
    def approve?(_call, _opts), do: false
  end

  defmodule Silent do
    @moduledoc "The questioner when none is configured: no one is there to answer."
    @behaviour Forge.Questioner

    @impl true
    def ask(_question, _opts), do: {:error, "no operator is there to answer"}
  end

  @doc false
  def no_tap(_stage, _entries, _state), do: :ok

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    config = config(name, opts)
    File.mkdir_p!(config.root)

    children = [
      {Registry, keys: :unique, name: config.registry, meta: [config: config]},
      {Registry, keys: :duplicate, name: config.events},
      {DynamicSupervisor, name: config.sessions},
      {Recovery, config}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Accepts an input for a session, which is made if it is new. `:ok` means that the input is durable
  and will be delivered at its lane's boundary. A later input with a queued id replaces it.
  """
  @spec input(atom(), String.t(), map()) :: :ok | {:error, term()}
  def input(host, session, %{id: id, lane: lane, source: source, content: content}) do
    input = %{
      "id" => id,
      "lane" => word(lane),
      "source" => word(source),
      "content" => content
    }

    with :ok <- valid(session, input), do: call(host, session, {:input, input})
  end

  @doc "Ends the running turn. What is queued stays until the next input."
  @spec cancel(atom(), String.t()) :: :ok | {:error, term()}
  def cancel(host, session), do: with_session(host, session, :cancel)

  @doc "Starts no new turn until `resume/2`. Inputs are still accepted."
  @spec suspend(atom(), String.t()) :: :ok | {:error, term()}
  def suspend(host, session), do: with_session(host, session, :suspend)

  @spec resume(atom(), String.t()) :: :ok | {:error, term()}
  def resume(host, session), do: with_session(host, session, :resume)

  @doc """
  Puts a session in plan mode, where only what reads runs, or takes it out again. It holds at once,
  for every call that has not started, and after a restart. A question that is open for an approval
  is refused when plan mode starts. A call or a job that is already running is not ended.
  """
  @spec mode(atom(), String.t(), :work | :plan) :: :ok | {:error, term()}
  def mode(host, session, mode) when mode in [:work, :plan] do
    with :ok <- valid_session(session), do: call(host, session, {:mode, Atom.to_string(mode)})
  end

  def mode(_host, _session, _mode), do: {:error, :invalid_mode}

  @doc """
  Starts a session again that was given up or that could not be started. A journal that is damaged
  stays refused.
  """
  @spec revive(atom(), String.t()) :: :ok | {:error, term()}
  def revive(host, session) do
    with :ok <- valid_session(session),
         {:ok, warden} <- ensure(config!(host), session) do
      GenServer.call(warden, :revive)
    end
  end

  @doc """
  Sends the calling process `{:forge, session, message}` for each delta, each piece of a call's
  output and each ended turn.
  """
  @spec subscribe(atom(), String.t()) :: :ok
  def subscribe(host, session) do
    {:ok, _owner} = Registry.register(config!(host).events, session, nil)
    :ok
  end

  @doc "What a session's journal holds now."
  @spec status(atom(), String.t()) :: {:ok, Projection.t()} | {:error, term()}
  def status(host, session) do
    with :ok <- valid_session(session),
         {:ok, commits} <- Journal.read(Path.join(config!(host).root, session)) do
      Projection.load(commits)
    end
  end

  @doc false
  def ensure(config, session) do
    case DynamicSupervisor.start_child(config.sessions, {Warden, {config, session}}) do
      {:ok, warden} -> {:ok, warden}
      {:error, {:already_started, warden}} -> {:ok, warden}
      {:error, reason} -> {:error, reason}
    end
  end

  # A session that does not exist is not made just to be told to stop.
  defp with_session(host, session, request) do
    with :ok <- valid_session(session) do
      if File.exists?(Journal.path(Path.join(config!(host).root, session))),
        do: call(host, session, request),
        else: {:error, :unknown_session}
    end
  end

  defp call(host, session, request),
    do: call(config!(host), session, request, System.monotonic_time(:millisecond) + @wait_ms)

  # Waits out a restart. A session that dies with the request in hand may or may not have taken it,
  # which only the caller can decide what to do about.
  defp call(config, session, request, deadline) do
    case attempt(config, session, request) do
      {:error, :restarting} = waiting ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(20)
          call(config, session, request, deadline)
        else
          waiting
        end

      done ->
        done
    end
  end

  defp attempt(config, session, request) do
    with {:ok, warden} <- ensure(config, session),
         {:ok, pid} <- locate(warden) do
      deliver(pid, request)
    end
  end

  # Nothing has been sent yet, so a warden that is gone or still starting its session is waited for.
  defp locate(warden) do
    GenServer.call(warden, :session)
  catch
    :exit, _reason -> {:error, :restarting}
  end

  defp deliver(pid, request) do
    GenServer.call(pid, request)
  catch
    # The process was already gone, so it took nothing.
    :exit, {:noproc, _call} -> {:error, :restarting}
    :exit, _reason -> {:error, :interrupted}
  end

  defp config(name, opts) do
    given = Map.new(opts)

    @defaults
    |> Map.merge(given)
    |> Map.merge(%{
      deadlines: Map.merge(@defaults.deadlines, Map.get(given, :deadlines, %{})),
      registry: Module.concat(name, Registry),
      events: Module.concat(name, Events),
      sessions: Module.concat(name, Sessions),
      ends_turn:
        for(
          %{"ends_turn" => true, "name" => tool} <- Map.get(given, :tools, []),
          into: MapSet.new(),
          do: tool
        )
    })
  end

  defp config!(host) do
    {:ok, config} = Registry.meta(Module.concat(host, Registry), :config)
    config
  end

  defp valid(session, %{"id" => id, "lane" => lane, "source" => source, "content" => content}) do
    with :ok <- valid_session(session) do
      cond do
        # The core counts an id in bytes.
        not (is_binary(id) and byte_size(id) in 1..128 and String.valid?(id) and
                 not String.match?(id, ~r/["\\\x00-\x1F]/)) ->
          {:error, :invalid_id}

        lane not in @lanes ->
          {:error, :invalid_lane}

        source not in @sources ->
          {:error, :invalid_source}

        not json?(content) ->
          {:error, :invalid_content}

        true ->
          :ok
      end
    end
  end

  # A lane or a source is an atom or a string. Anything else is left to be refused.
  defp word(value) when is_atom(value), do: Atom.to_string(value)
  defp word(value), do: value

  # The session names a directory.
  defp valid_session(session) do
    if is_binary(session) and Regex.match?(@id, session),
      do: :ok,
      else: {:error, :invalid_session}
  end

  defp json?(content) do
    byte_size(JSON.encode!(content)) <= @max_content
  rescue
    _error -> false
  end
end
