# Origin: wanda
defmodule Wanda.Bridge.Main do
  @moduledoc """
  Starts a bridge as a service, from the environment:

    * `WANDA_BRIDGE_TREE` the work tree of the tools
    * `WANDA_BRIDGE_STATE` the directory of the sessions, outside the tree
    * `WANDA_BRIDGE_SOCKET` the Unix socket to listen on
    * `WANDA_BRIDGE_CORE` and `WANDA_BRIDGE_EXECUTOR` the two binaries
    * `WANDA_BRIDGE_ACCESS` `read` (the default), `edit` or `work`
    * `WANDA_BRIDGE_POLICY` a policy file outside the tree (optional)
  """

  alias Wanda.{Bridge, Core}

  @access %{"read" => :read, "edit" => :edit, "work" => :work}

  @doc "Runs until the host or the socket fails, which stops the system with status 1."
  @spec run() :: no_return()
  def run do
    log_to_stderr()
    # A start that fails is told, not crashed on.
    Process.flag(:trap_exit, true)

    case start(System.get_env()) do
      {:ok, supervisor} ->
        watch(supervisor)

      {:error, message} ->
        IO.puts(:stderr, "wanda-bridge: #{message}")
        System.halt(1)
    end
  end

  @doc "Starts the bridge and its socket from `env`, under one supervisor."
  @spec start(%{optional(String.t()) => String.t()}) :: {:ok, pid()} | {:error, String.t()}
  def start(env) do
    with {:ok, config} <- config(env) do
      children = [
        {Bridge, [name: Wanda.Bridge] ++ Keyword.delete(config, :path)},
        {Bridge.Server, bridge: Wanda.Bridge, path: config[:path], access: config[:access]}
      ]

      case Supervisor.start_link(children, strategy: :rest_for_one) do
        {:ok, supervisor} -> {:ok, supervisor}
        {:error, reason} -> {:error, "it did not start: #{inspect(reason)}"}
      end
    end
  end

  @doc "Reads and checks the settings."
  @spec config(%{optional(String.t()) => String.t()}) :: {:ok, keyword()} | {:error, String.t()}
  def config(env) do
    with {:ok, tree} <- path(env, "WANDA_BRIDGE_TREE"),
         {:ok, state} <- path(env, "WANDA_BRIDGE_STATE"),
         {:ok, socket} <- path(env, "WANDA_BRIDGE_SOCKET"),
         {:ok, core} <- path(env, "WANDA_BRIDGE_CORE"),
         {:ok, executor} <- path(env, "WANDA_BRIDGE_EXECUTOR"),
         {:ok, access} <- access(Map.get(env, "WANDA_BRIDGE_ACCESS", "read")),
         {:ok, policy} <- policy(env),
         :ok <- check(File.dir?(tree), "WANDA_BRIDGE_TREE is not a directory"),
         :ok <- apart(tree, state, "WANDA_BRIDGE_STATE"),
         :ok <- apart(tree, socket, "WANDA_BRIDGE_SOCKET"),
         :ok <- apart(tree, policy, "WANDA_BRIDGE_POLICY") do
      {:ok,
       tree: tree,
       state: state,
       path: socket,
       core: Core.command(core),
       executor: executor,
       access: access,
       policy: policy}
    end
  end

  defp path(env, name) do
    case Map.get(env, name, "") do
      "/" <> _rest = path -> {:ok, Path.expand(path)}
      "" -> {:error, "#{name} is not set"}
      _relative -> {:error, "#{name} must be an absolute path"}
    end
  end

  defp policy(env) do
    if Map.get(env, "WANDA_BRIDGE_POLICY", "") == "",
      do: {:ok, nil},
      else: path(env, "WANDA_BRIDGE_POLICY")
  end

  defp access(access) do
    case Map.fetch(@access, access) do
      {:ok, access} -> {:ok, access}
      :error -> {:error, "WANDA_BRIDGE_ACCESS must be read, edit or work"}
    end
  end

  # The tools can change what is in the tree, so nothing that governs them may be in it.
  defp apart(_tree, nil, _name), do: :ok

  defp apart(tree, other, name) do
    tree = real(tree)
    other = real(other)

    check(
      not within?(other, tree) and not within?(tree, other),
      "#{name} and the work tree must be apart"
    )
  end

  defp within?(path, directory),
    do:
      path == directory or String.starts_with?(path, String.trim_trailing(directory, "/") <> "/")

  # The path with every link in it followed, as far as it exists.
  defp real(path, hops \\ 40) do
    [root | parts] = Path.split(path)

    Enum.reduce(parts, root, fn part, done ->
      next = Path.join(done, part)

      case File.read_link(next) do
        {:ok, target} when hops > 0 -> real(Path.expand(target, done), hops - 1)
        _not_a_link -> next
      end
    end)
  end

  defp check(true, _message), do: :ok
  defp check(false, message), do: {:error, message}

  # Waits for the supervisor, so that a bridge that cannot go on ends the service.
  defp watch(supervisor) do
    monitor = Process.monitor(supervisor)

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> System.halt(1)
    end
  end

  defp log_to_stderr do
    :ok = :logger.remove_handler(:default)

    :ok =
      :logger.add_handler(:default, :logger_std_h, %{config: %{type: :standard_error}})
  end
end
