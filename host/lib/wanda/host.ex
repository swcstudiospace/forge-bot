# Origin: wanda
defmodule Wanda.Host do
  @moduledoc """
  The sessions of one host, and the way in to them.

  Options: `name` (an atom), `root` (the directory of the sessions), `core` (from
  `Wanda.Core.command/1`), `tools`, `max_model_calls`, `provider`, `executor`, `approver`,
  `questioner`, `policy` and `hooks` (each `{module, opts}`), `hook_points`, `work_tree`, and the
  limits below with their defaults. `name`, `root`, `core`, `provider` and `executor` are required,
  and an option that is not named here is refused. `max_journal_bytes` bounds what one session
  keeps. Without an approver every call that asks is refused, without a questioner no question is
  answered, and without a policy each tool keeps the decision that it declares.

  `timeouts` bounds, in milliseconds or `:infinity`, each task of a turn: `model` (10 minutes),
  `tool` (30 minutes), `hook` (1 minute), `approval` and `question` (24 hours).

  `work_tree` is the directory that the tools can change. A `Wanda.Policy.JsonFile` inside it is
  refused, since the model could rewrite its own rules. It is required when that policy is used
  with a `Wanda.Executor.Guest` given as `guest`, which runs on this machine.
  """

  use Supervisor

  alias Wanda.{Journal, Projection, Recovery, Warden}

  @defaults %{
    tools: [],
    max_model_calls: 50,
    max_journal_bytes: 268_435_456,
    approver: {Wanda.Host.Refuse, nil},
    questioner: {Wanda.Host.Silent, nil},
    policy: nil,
    hooks: {nil, nil},
    hook_points: [],
    max_failures: 5,
    stable_ms: 30_000,
    backoff: {250, 30_000},
    recover_every_ms: 200,
    recover_within_ms: 86_400_000,
    timeouts: %{
      model: 600_000,
      tool: 1_800_000,
      hook: 60_000,
      approval: 86_400_000,
      question: 86_400_000
    },
    tap: &__MODULE__.no_tap/3
  }

  @required [:name, :root, :core, :provider, :executor]
  @options @required ++ [:work_tree | Map.keys(@defaults)]
  @classes ~w(read write execute external)
  @decisions ~w(allow ask deny)

  @lanes ~w(steering aside follow_up continuation)
  @sources ~w(operator runtime)
  @id ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @max_content 1_048_576
  # Overall bound for one Host.call (locate + deliver, across restarts). A core step takes at
  # most 30 s, so this also bounds how long a caller can be held by a slow/busy session.
  @wait_ms 30_000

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
  def init(opts_or_config) do
    # Validation lives here so a direct init/1 or child-spec start cannot bypass it.
    config =
      case opts_or_config do
        opts when is_list(opts) -> config(opts)
        %{} = given -> config(pick_options(given))
        _other -> refuse("options are a keyword list")
      end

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
  stays refused. A session that was never made is `:unknown_session`.
  """
  @spec revive(atom(), String.t()) :: :ok | {:error, term()}
  def revive(host, session) do
    with :ok <- valid_session(session),
         config = config!(host),
         :ok <- known(config, session),
         {:ok, warden} <- ensure(config, session) do
      revive_call(warden)
    end
  end

  # A warden still starting a long journal must not crash the reviving caller.
  defp revive_call(warden) do
    GenServer.call(warden, :revive, @wait_ms)
  catch
    :exit, _reason -> {:error, :restarting}
  end

  @doc false
  # Re-resolved at each turn (see Wanda.Session): true unless a JsonFile policy now
  # resolves inside the work tree (or not at all).
  def policy_allowed?(%{policy: {Wanda.Policy.JsonFile, path}} = config) do
    case Map.fetch(config, :work_tree) do
      :error -> not guest_executor?(config.executor)
      {:ok, tree} ->
        resolved_path = resolve(path)
        resolved_tree = resolve(tree)
        resolved_path != :unresolved and resolved_tree != :unresolved and
          not inside?(resolved_path, resolved_tree)
    end
  end

  def policy_allowed?(_config), do: true

  # A session that could not be started may have a warden and no journal.
  defp known(config, session) do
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
      if journal?(config!(host), session),
        do: call(host, session, request),
        else: {:error, :unknown_session}
    end
  end

  defp call(host, session, request),
    do: call(config!(host), session, request, System.monotonic_time(:millisecond) + @wait_ms)

  # Waits out a restart. A session that dies with the request in hand may or may not have taken it,
  # which only the caller can decide what to do about.
  defp call(config, session, request, deadline), do: call(config, session, request, deadline, nil)

  # The warden is ensured once and reused across retries (F-90): only a dead
  # warden is re-ensured, so retries cannot start a second warden/session race.
  # An exhausted budget answers {:error, :restarting} to the caller.
  defp call(config, session, request, deadline, warden) do
    case attempt(config, session, request, deadline, warden) do
      {:error, :restarting, warden} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(20)
          call(config, session, request, deadline, warden)
        else
          {:error, :restarting}
        end

      done ->
        done
    end
  end

  # Only @options are taken from a stored config map: internal keys (registry/events/
  # sessions/ends_turn, atom or string) and any other extras are re-derived, not refused.
  @internal [:registry, :events, :sessions, :ends_turn]

  defp pick_options(given) do
    allowed = Enum.map(@options ++ @internal, &Atom.to_string/1)

    unknown =
      given
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 in allowed))

    with [_ | _] <- unknown, do: refuse("unknown options: #{inspect(unknown)}")

    # Prefer the atom key when both forms are present: yielding both would put a
    # duplicate key in the keyword list and let Map.new/1 pick arbitrarily.
    for key <- @options,
        {:ok, value} <- [fetch_option(given, key)],
        do: {key, value}
  end

  defp fetch_option(given, key) do
    case Map.fetch(given, key) do
      {:ok, _value} = ok -> ok
      :error -> Map.fetch(given, Atom.to_string(key))
    end
  end

  defp attempt(config, session, request, deadline, warden) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :restarting, warden}
    else
      warden =
        if is_pid(warden) and Process.alive?(warden),
          do: {:ok, warden},
          else: ensure(config, session)

      case warden do
        {:ok, warden} ->
          case locate(warden, remaining) do
            {:ok, pid} ->
              case deliver(pid, request, deadline - System.monotonic_time(:millisecond)) do
                {:error, :restarting} -> {:error, :restarting, warden}
                done -> done
              end

            {:error, :restarting} ->
              {:error, :restarting, warden}

            other ->
              other
          end

        {:error, _reason} = error ->
          {:error, :restarting, nil} |> tap_error(error)
      end
    end
  end

  # ensure/2 failure also waits out the budget as :restarting (nothing was sent).
  defp tap_error(waiting, _error), do: waiting

  # Nothing has been sent yet, so a warden that is gone or still starting its session is waited for.
  defp locate(warden, remaining) when remaining > 0 do
    GenServer.call(warden, :session, remaining)
  catch
    :exit, _reason -> {:error, :restarting}
  end

  defp locate(_warden, _remaining), do: {:error, :restarting}

  defp deliver(_pid, _request, remaining) when remaining <= 0, do: {:error, :restarting}

  defp deliver(pid, request, remaining) do
    GenServer.call(pid, request, remaining)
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

    config = Map.merge(@defaults, given)
    check_core(config.core)
    check_tools(config.tools)
    check_policy(config)
    name = config.name

    Map.merge(config, %{
      timeouts: timeouts(config.timeouts),
      registry: Module.concat(name, Registry),
      events: Module.concat(name, Events),
      sessions: Module.concat(name, Sessions),
      ends_turn:
        for(%{"ends_turn" => true, "name" => tool} <- config.tools, into: MapSet.new(), do: tool)
    })
  end

  defp refuse(message), do: raise(ArgumentError, "Wanda.Host: " <> message)

  # Only existence and the executable bit are checked here: an empty or ill-formed
  # executable passes start and fails at Core.open when a session first tries to run it.
  defp check_core({nil, _args}), do: refuse("the core needs qemu-x86_64, which is not found")

  defp check_core({executable, args}) when is_binary(executable) and is_list(args) do
    unless Enum.all?(args, &is_binary/1),
      do: refuse("core arguments must be strings: #{inspect(args)}")

    unless File.regular?(executable), do: refuse("no core at #{executable}")

    unless executable?(executable),
      do: refuse("no core at #{executable} (not executable)")
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _error -> false
    end
  end

  defp check_core(_other), do: refuse("core is what Wanda.Core.command/1 gives")

  # The core refuses a whole turn for one tool that it cannot read.
  defp check_tools(tools) do
    unless is_list(tools), do: refuse("tools is a list")

    for tool <- tools, not tool?(tool), do: refuse("not a tool: #{inspect(tool, limit: 10)}")

    names = Enum.map(tools, & &1["name"])

    twice =
      names
      |> Enum.frequencies()
      |> Enum.flat_map(fn {name, count} -> if count > 1, do: [name], else: [] end)
      |> Enum.sort()

    with [_ | _] <- twice, do: refuse("tools named twice: #{inspect(twice)}")
  end

  defp tool?(%{"name" => name, "class" => class} = tool) when class in @classes do
    # Extra keys are tolerated (forwarded/tolerated as before; not sent to the core, which
    # receives only @tool_fields). Known fields are validated; description/parameters, when
    # present, must be of the shape declarations use, else first turn would fail per-call.
    json?(tool) and json_safe?(tool) and
      (not Map.has_key?(tool, "description") or
         (is_binary(tool["description"]) and String.valid?(tool["description"]))) and
      (not Map.has_key?(tool, "parameters") or parameters?(tool["parameters"])) and
      name?(name) and Map.get(tool, "decision", "ask") in @decisions and
      is_boolean(Map.get(tool, "interruptible", false)) and
      is_boolean(Map.get(tool, "ends_turn", false)) and
      names?(Map.get(tool, "required", [])) and
      Map.get(tool, "required", []) ==
        Enum.uniq(Map.get(tool, "required", [])) and
      required_consistent?(tool)
  end

  # When parameters declare properties, the top-level required must name only those.
  defp required_consistent?(tool) do
    case Map.get(tool, "parameters") do
      params when is_map(params) ->
        case prop_keys(params) do
          keys when is_list(keys) -> Enum.all?(Map.get(tool, "required", []), &(&1 in keys))
          _other -> false
        end

      _other ->
        true
    end
  end

  # Property names as strings (atom and string keys both encode to the same JSON
  # name), or nil when `properties` is present but not a map.
  defp prop_keys(params) do
    # String and atom spellings together are ambiguous (F-86): refuse rather
    # than silently letting one win and encoding differently to the core.
    if Map.has_key?(params, "properties") and Map.has_key?(params, :properties) do
      nil
    else
      props = Map.get(params, "properties", Map.get(params, :properties, %{}))

      if is_map(props),
        do: Enum.map(Map.keys(props), &key_string/1),
        else: nil
    end
  end

  defp key_string(key) when is_binary(key), do: key
  defp key_string(key) when is_atom(key), do: Atom.to_string(key)
  defp key_string(_key), do: :__invalid_key__

  defp json?(value) do
    JSON.encode!(value)
    true
  rescue
    _error -> false
  end

  defp tool?(_other), do: false

  defp names?(names), do: is_list(names) and Enum.all?(names, &name?/1)

  # Deep JSON-safety: no key or value that JSON cannot encode (tuples, pids,
  # functions, invalid UTF-8). Atom keys/values encode to their name as a string
  # through JSON.encode!/1, so declaration helpers using atom keys are accepted.
  defp json_safe?(value) when is_map(value),
    do:
      Enum.all?(value, fn {k, v} ->
        (is_binary(k) and String.valid?(k) or is_atom(k)) and json_safe?(v)
      end)

  defp json_safe?(value) when is_list(value), do: Enum.all?(value, &json_safe?/1)
  defp json_safe?(value) when is_binary(value), do: String.valid?(value)
  defp json_safe?(value) when is_number(value) or is_boolean(value) or is_nil(value), do: true
  defp json_safe?(value) when is_atom(value), do: true
  defp json_safe?(_value), do: false

  defp parameters?(params) when is_map(params) do
    required = Map.get(params, "required", Map.get(params, :required, []))
    keys = prop_keys(params)

    not (Map.has_key?(params, "required") and Map.has_key?(params, :required)) and
      json_safe?(params) and is_list(keys) and is_list(required) and
      Enum.all?(required, &name?/1) and required == Enum.uniq(required) and
      Enum.all?(required, &(&1 in keys))
  end

  defp parameters?(_other), do: false

  # A name or an id as the core takes it, counted in bytes.
  defp name?(name) do
    is_binary(name) and byte_size(name) in 1..128 and String.valid?(name) and
      name == String.trim(name) and
      not String.match?(name, ~r/["\\\s\x00-\x1F\x7F]/)
  end

  defp timeouts(given) do
    unless is_map(given), do: refuse("timeouts is a map")

    # Capped at one day: Process.send_after/3 behaviour is undefined past the
    # timers' range, so an unbounded value must be refused here, not at task start.
    for {kind, within} <- given,
        not (is_map_key(@defaults.timeouts, kind) and
               (within == :infinity or (is_integer(within) and within in 1..86_400_000))),
        do: refuse("not a timeout: #{inspect({kind, within})}")

    Map.merge(@defaults.timeouts, given)
  end

  # The tools write anywhere in the work tree, so rules kept there are the model's to change.
  defp check_policy(%{policy: {Wanda.Policy.JsonFile, path}} = config) do
    case Map.fetch(config, :work_tree) do
      {:ok, tree} ->
        resolved_path = resolve(path)
        resolved_tree = resolve(tree)

        cond do
          # Fail closed: an unresolved (looped/over-long) link cannot be shown outside.
          resolved_path == :unresolved or resolved_tree == :unresolved ->
            refuse("cannot resolve the policy file #{path} or work tree #{tree} for symlink loops")

          inside?(resolved_path, resolved_tree) ->
            refuse("the policy file #{path} is inside the work tree #{tree}")

          true ->
            :ok
        end

      :error ->
        # Fail closed for the on-machine guest however its opts are shaped (keyword, map,
        # atom, ...): without work_tree the policy file cannot be shown outside it.
        if guest_executor?(config.executor),
          do: refuse("give work_tree, so that the policy file is known to be outside it")
    end
  end

  defp check_policy(_config), do: :ok

  defp guest_executor?({Wanda.Executor.Guest, _opts}), do: true
  defp guest_executor?(Wanda.Executor.Guest), do: true
  defp guest_executor?(_other), do: false

  defp inside?(path, tree),
    do: path == tree or String.starts_with?(path, String.trim_trailing(tree, "/") <> "/")

  # The path with its symbolic links followed, as far as it exists; :unresolved on a loop.
  # Remaining components are kept after a link (its target may be relative, with ..).
  defp resolve(path, links \\ 40) do
    # An empty (or ~) path names nothing definite: refuse it rather than resolving to cwd.
    # A "~" component anywhere (e.g. foo/~/baz) is likewise unresolved, never literal.
    # A cwd failure (File.cwd!/0 raises) is :unresolved (fail closed, deny-all at
    # turn time), never an exception that crashes the session process.
    cond do
      not is_binary(path) or path == "" ->
        :unresolved

      "~" in Path.split(path) or String.starts_with?(path, "~/") ->
        :unresolved

      true ->
        try do
          resolve_path(path, links)
        rescue
          _error -> :unresolved
        end
    end
  end

  defp resolve_path(path, links) do
    # Made absolute without collapsing "." or "..": those are walked below, after any
    # preceding symlink has been followed, as the kernel would walk them.
    absolute =
      if Path.type(path) == :absolute, do: path, else: Path.join(File.cwd!(), path)

    [top | parts] = Path.split(absolute)
    resolve_parts(top, parts, links)
  end

  defp resolve_parts(dir, [], _links), do: dir
  defp resolve_parts(dir, ["." | rest], links), do: resolve_parts(dir, rest, links)

  # ".." climbs from the *kernel-resolved* dir, not the lexical one: if dir (or a
  # component of it) is itself a symlink, dirname/1 of the lexical path would climb
  # to the wrong parent. Re-resolving dir first restores kernel semantics.
  defp resolve_parts(_dir, [".." | _rest], links) when links <= 0, do: :unresolved

  defp resolve_parts(dir, [".." | rest], links) do
    # The re-resolution consumes link budget too, so a loop through ".." cannot
    # restart resolution forever at the same count.
    case resolve_path(dir, links - 1) do
      :unresolved -> :unresolved
      resolved -> resolve_parts(Path.dirname(resolved), rest, links - 1)
    end
  end

  defp resolve_parts(dir, [part | rest], links) do
    next = Path.join(dir, part)

    case File.read_link(next) do
      {:ok, target} when links > 0 ->
        if Path.type(target) == :absolute do
          [top | parts] = Path.split(target)
          resolve_parts(top, parts ++ rest, links - 1)
        else
          # A relative target is resolved against the directory containing the
          # symlink, kernel-resolved first (dir may itself contain a symlink).
          case resolve_path(dir, links - 1) do
            :unresolved -> :unresolved
            resolved -> resolve_parts(resolved, Path.split(target) ++ rest, links - 1)
          end
        end

      {:ok, _target} ->
        :unresolved

      _no_link ->
        resolve_parts(next, rest, links)
    end
  end

  defp config!(host) do
    {:ok, config} = Registry.meta(Module.concat(host, Registry), :config)
    config
  end

  defp valid(session, input = %{"id" => id, "lane" => lane, "source" => source, "content" => content}) do
    with :ok <- valid_session(session) do
      cond do
        not name?(id) -> {:error, :invalid_id}
        lane not in @lanes -> {:error, :invalid_lane}
        source not in @sources -> {:error, :invalid_source}
        true -> sized(input, content)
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
  # It counts the whole accepted entry plus a fixed envelope allowance (commit frame,
  # seq/at, braces), not the bare content, so the journal bound is not undercounted.
  @entry_overhead 256

  defp sized(input, content) do
    if byte_size(JSON.encode!(content)) <= @max_content do
      {:ok, byte_size(JSON.encode!(input)) + @entry_overhead}
    else
      {:error, :invalid_content}
    end
  rescue
    _error -> {:error, :invalid_content}
  end
end
