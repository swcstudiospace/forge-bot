# Origin: wanda
defmodule Wanda.Host do
  @moduledoc """
  The sessions of one host, and the way in to them.

  Options: `name` (an atom), `root` (the directory of the sessions), `core` (from
  `Wanda.Core.command/1`), `tools`, `max_model_calls`, `provider`, `executor`, `approver`,
  `questioner`, `policy` and `hooks` (each `{module, opts}`), `hook_points`, `work_tree`, and the
  limits below with their defaults. `name`, `root`, `core`, `provider` and `executor` are required,
  and an option that is not named here is refused. `max_journal_bytes` bounds what one session
  keeps. `system` is the system prompt (default empty). `window` is the model's context window in
  tokens, 1,000 to 1,000,000: with one, a context is compacted to fit it and `Wanda.History`'s
  `history_search` is added to the tools. Without one (the default) nothing is compacted. The name
  `history_search` is reserved: a declared tool of that name may differ from
  `Wanda.History.declaration/0` only in its `decision`. Without an approver every call that asks is
  refused, without a questioner no question is answered, and without a policy each tool keeps the
  decision that it declares.

  `timeouts` bounds, in milliseconds or `:infinity`, each task of a turn: `model` (10 minutes),
  `tool` (30 minutes), `hook` (1 minute), `approval` and `question` (24 hours).

  `work_tree` is the directory that the tools can change. A `Wanda.Policy.JsonFile` inside it is
  refused, since the model could rewrite its own rules, and so is a core inside it, which decides
  what a call may do. It is required when that policy is used with a `Wanda.Executor.Guest` given
  as `guest`, which runs on this machine.
  """

  use Supervisor

  import Bitwise, only: [band: 2]

  alias Wanda.{History, Journal, Projection, Recovery, Warden}
  alias Wanda.Host.Config

  @required [:name, :root, :core, :provider, :executor]
  # Every field of the config but those that the host works out itself.
  @options Map.keys(Config.__struct__()) --
             [:__struct__, :registry, :events, :sessions, :ends_turn, :definitions]
  @classes ~w(read write execute external)
  @decisions ~w(allow ask deny)

  @lanes ~w(steering aside follow_up continuation)
  @sources ~w(operator runtime)
  @id ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @max_content 1_048_576
  # The most tools, or required names of one tool, that the core takes (`MAX_LIST`).
  @max_list 256
  @wait_ms 5_000
  # Longer than the 30 s that a session may wait for one step of its core.
  @call_ms 40_000

  defmodule Refuse do
    @moduledoc "The approver when none is configured: it refuses."
    @behaviour Wanda.Approver

    @impl true
    def approve?(_call, _opts), do: false
  end

  defmodule Silent do
    @moduledoc "The questioner when none is configured: no one is there to answer."
    @behaviour Wanda.Questioner

    @impl true
    def ask(_question, _opts), do: {:error, "no operator is there to answer"}
  end

  @doc false
  def no_tap(_stage, _entries, _state), do: :ok

  @doc "Starts a host. Raises `ArgumentError` for options that no session could run with."
  def start_link(opts) do
    config = config(opts)
    Supervisor.start_link(__MODULE__, config, name: Keyword.fetch!(opts, :name))
  end

  @impl true
  def init(%Config{} = config) do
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

    with {:ok, size} <- valid(session, input), do: call(host, session, {:input, input, size})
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
  stays refused. A session that was never made is `:unknown_session`. As with the other requests,
  `:interrupted` means that the revival may or may not have been taken.
  """
  @spec revive(atom(), String.t()) :: :ok | {:error, term()}
  def revive(host, session) do
    with :ok <- valid_session(session),
         config = config!(host),
         :ok <- made(config, session),
         {:ok, warden} <- ensure(config, session) do
      # The warden may be gone by now, or still loading a long journal.
      deliver(warden, :revive)
    end
  end

  # A session that could not be started may have a warden and no journal.
  defp made(config, session) do
    if Registry.lookup(config.registry, session) != [] or journal?(config, session),
      do: :ok,
      else: {:error, :unknown_session}
  end

  defp journal?(config, session),
    do: File.exists?(Journal.path(Path.join(config.root, session)))

  @doc """
  Sends the calling process `{:wanda, session, message}` for each delta, each piece of a call's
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
  def ensure(%Config{} = config, session) do
    case DynamicSupervisor.start_child(config.sessions, {Warden, {config, session}}) do
      {:ok, warden} -> {:ok, warden}
      {:error, {:already_started, warden}} -> {:ok, warden}
      {:error, reason} -> {:error, reason}
    end
  end

  # A session that does not exist is not made just to be told to stop.
  defp with_session(host, session, request) do
    with :ok <- valid_session(session) do
      if journal?(config!(host), session),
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
  # Loading a long journal can take longer than a call's default wait.
  defp locate(warden) do
    GenServer.call(warden, :session, @call_ms)
  catch
    :exit, _reason -> {:error, :restarting}
  end

  defp deliver(pid, request) do
    GenServer.call(pid, request, @call_ms)
  catch
    # The process was already gone, so it took nothing.
    :exit, {:noproc, _call} -> {:error, :restarting}
    :exit, _reason -> {:error, :interrupted}
  end

  defp config(opts) do
    given = Map.new(opts)

    with [_ | _] = unknown <- Map.keys(given) -- @options,
         do: refuse("unknown options: #{inspect(unknown)}")

    with [_ | _] = missing <- @required -- Map.keys(given),
         do: refuse("missing options: #{inspect(missing)}")

    name = given.name

    own = %{
      registry: Module.concat(name, Registry),
      events: Module.concat(name, Events),
      sessions: Module.concat(name, Sessions)
    }

    config = with_history(struct!(Config, Map.merge(given, own)))
    check_system(config.system)
    check_window(config.window)
    check_core(config.core)
    check_tools(config.tools)
    check_work_tree(given)
    check_policy(config)
    check_core_place(config)

    ends_turn =
      for %{"ends_turn" => true, "name" => tool} <- config.tools, into: MapSet.new(), do: tool

    %{
      config
      | ends_turn: ends_turn,
        timeouts: timeouts(config.timeouts),
        definitions: definitions(config)
    }
  end

  # What compaction removes, the model can look up.
  defp with_history(%Config{window: window, tools: tools} = config)
       when window != nil and is_list(tools) do
    if Enum.any?(tools, &match?(%{"name" => "history_search"}, &1)),
      do: config,
      else: %{config | tools: tools ++ [History.declaration()]}
  end

  defp with_history(config), do: config

  # As the journal gives it back, so that what is configured compares equal to what was told.
  defp definitions(%Config{system: system, tools: tools}) do
    tools = Enum.map(tools, &Map.take(&1, ["name", "description", "parameters"]))
    %{"system" => system, "tools" => tools} |> JSON.encode!() |> JSON.decode!()
  end

  defp check_system(system) do
    unless is_binary(system) and String.valid?(system), do: refuse("system is a string")
  end

  defp check_window(nil), do: :ok
  # Past this the context could hold more messages than the core plans at once.
  defp check_window(window) when is_integer(window) and window in 1_000..1_000_000, do: :ok
  defp check_window(_other), do: refuse("window is 1,000 to 1,000,000 tokens, or nil")

  @spec refuse(String.t()) :: no_return()
  defp refuse(message), do: raise(ArgumentError, "Wanda.Host: " <> message)

  # A core that cannot be started would fail every session at its first turn.
  defp check_core({nil, _args}), do: refuse("the core needs qemu-x86_64, which is not found")

  defp check_core({executable, args}) when is_binary(executable) and is_list(args) do
    unless Enum.all?(args, &is_binary/1),
      do: refuse("core arguments are strings: #{inspect(args)}")

    unless executable?(executable), do: refuse("no core at #{executable} that can be run")

    check_behind_qemu(executable, args)
  end

  defp check_core(_other), do: refuse("core is what Wanda.Core.command/1 gives")

  # Under QEMU the core is the last argument (`Wanda.Core.command/1`), and QEMU too runs only an
  # executable file.
  defp check_behind_qemu(executable, args) do
    if String.starts_with?(Path.basename(executable), "qemu-") and
         not executable?(List.last(args, "")),
       do: refuse("no core behind #{executable}: #{inspect(args)}")

    :ok
  end

  defp executable?(path) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: mode}} when band(mode, 0o111) != 0,
      File.stat(path)
    )
  end

  # The core refuses a whole turn for one tool that it cannot read.
  defp check_tools(tools) do
    unless is_list(tools) and length(tools) <= @max_list,
      do: refuse("tools is a list of at most #{@max_list}")

    for tool <- tools, not tool?(tool), do: refuse("not a tool: #{inspect(tool, limit: 10)}")

    names = Enum.map(tools, & &1["name"])

    with [_ | _] = twice <- names -- Enum.uniq(names),
         do: refuse("tools named twice: #{inspect(twice)}")

    check_reserved(tools)
  end

  # The session answers `history_search` itself, so a tool of the user's of that name never runs.
  defp check_reserved(tools) do
    name = History.name()
    own = Map.delete(History.declaration(), "decision")

    if Enum.any?(tools, &(&1["name"] == name and Map.delete(&1, "decision") != own)),
      do:
        refuse(
          "#{name} is the host's own tool: declare Wanda.History.declaration/0, " <>
            "changing at most its decision, or use another name"
        )
  end

  defp tool?(%{"name" => name, "class" => class} = tool) when class in @classes do
    name?(name) and Map.get(tool, "decision", "ask") in @decisions and
      is_boolean(Map.get(tool, "interruptible", false)) and
      is_boolean(Map.get(tool, "ends_turn", false)) and
      names?(Map.get(tool, "required", []))
  end

  defp tool?(_not_a_tool), do: false

  defp names?(names),
    do: is_list(names) and length(names) <= @max_list and Enum.all?(names, &name?/1)

  # A name or an id as the core takes it, counted in bytes.
  defp name?(name) do
    is_binary(name) and byte_size(name) in 1..128 and String.valid?(name) and
      not String.match?(name, ~r/["\\\x00-\x1F]/)
  end

  defp timeouts(given) do
    unless is_map(given), do: refuse("timeouts is a map")
    defaults = Config.default_timeouts()

    # Only the kinds of the defaults are taken, each with a positive time or `:infinity`.
    for {kind, within} <- given,
        not (is_map_key(defaults, kind) and
               (within == :infinity or (is_integer(within) and within > 0))),
        do: refuse("not a timeout: #{inspect({kind, within})}")

    Map.merge(defaults, given)
  end

  defp check_work_tree(%{work_tree: tree}) when not is_binary(tree),
    do: refuse("work_tree must be a path")

  defp check_work_tree(_config), do: :ok

  # The tools write anywhere in the work tree, so rules kept there are the model's to change.
  defp check_policy(%Config{policy: {Wanda.Policy.JsonFile, path}} = config) do
    if not is_binary(path), do: refuse("the policy file's path must be a string")

    case config do
      %{work_tree: tree} when is_binary(tree) ->
        refuse_in_tree("the policy file", path, tree)

      %{executor: {Wanda.Executor.Guest, opts}} ->
        if Keyword.has_key?(opts, :guest),
          do: refuse("give work_tree, so that the policy file is known to be outside it")

      _no_tree ->
        :ok
    end
  end

  defp check_policy(_other_policy_or_none), do: :ok

  # The core binary, which under QEMU is one of the arguments.
  defp check_core_place(%Config{work_tree: tree, core: {executable, args}})
       when is_binary(tree) do
    [executable | args]
    |> Enum.filter(&File.regular?/1)
    |> Enum.each(&refuse_in_tree("the core", &1, tree))
  end

  defp check_core_place(_config), do: :ok

  # A link or a directory inside the tree on the way to the file would let the tools point it
  # elsewhere: they can put a link where the directory is, even if `..` leads out of it again.
  defp refuse_in_tree(what, path, tree) do
    {resolved, passed} = resolve(path)
    {real_tree, _passed} = resolve(tree)

    if inside?(Path.expand(path), Path.expand(tree)) or
         Enum.any?([resolved | passed], &inside?(&1, real_tree)),
       do: refuse("#{what} #{path} is inside the work tree #{tree}, or reached through it")
  end

  defp inside?(path, tree),
    do: path == tree or String.starts_with?(path, String.trim_trailing(tree, "/") <> "/")

  # The path with its symbolic links followed, as far as it exists, and every name passed on the
  # way. `..` is taken after the links before it, as the kernel takes it, so `Path.expand/1` is not
  # used here.
  defp resolve(path) do
    [top | parts] = path |> Path.absname() |> Path.split()
    follow(top, parts, 40, [])
  end

  # `dir` has had its links followed, so its parent is the real one.
  defp follow(dir, [], _links, passed), do: {dir, passed}
  defp follow(dir, ["." | rest], links, passed), do: follow(dir, rest, links, passed)

  defp follow(dir, [".." | rest], links, passed),
    do: follow(Path.dirname(dir), rest, links, passed)

  defp follow(dir, [part | rest], links, passed) do
    next = Path.join(dir, part)

    case File.read_link(next) do
      {:ok, target} ->
        # As the kernel, which gives up on such a path: where it leads is not known.
        if links == 0, do: refuse("too many links on the way to #{next}")

        case Path.split(target) do
          ["/" | parts] -> follow("/", parts ++ rest, links - 1, [next | passed])
          parts -> follow(dir, parts ++ rest, links - 1, [next | passed])
        end

      {:error, _not_a_link} ->
        follow(next, rest, links, [next | passed])
    end
  end

  defp config!(host) do
    {:ok, config} = Registry.meta(Module.concat(host, Registry), :config)
    config
  end

  defp valid(session, %{"id" => id, "lane" => lane, "source" => source, "content" => content}) do
    with :ok <- valid_session(session) do
      cond do
        not name?(id) -> {:error, :invalid_id}
        lane not in @lanes -> {:error, :invalid_lane}
        source not in @sources -> {:error, :invalid_source}
        true -> sized(content)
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

  # The size is worked out once: the session needs it to see whether its journal has room.
  defp sized(content) do
    case byte_size(JSON.encode!(content)) do
      size when size <= @max_content -> {:ok, size}
      _larger -> {:error, :invalid_content}
    end
  rescue
    _error -> {:error, :invalid_content}
  end
end
