# Origin: wanda
defmodule Wanda.Bridge.Main do
  @moduledoc """
  Starts a bridge as a service, from the environment:

    * `WANDA_BRIDGE_TREE` the work tree of the tools
    * `WANDA_BRIDGE_STATE` the directory of the sessions, outside the tree
    * `WANDA_BRIDGE_SOCKET` the Unix socket to listen on, unless one is handed over as systemd
      does it (`LISTEN_PID`, `LISTEN_FDS`; deploy/wanda-bridge.socket)
    * `WANDA_BRIDGE_CORE` and `WANDA_BRIDGE_EXECUTOR` the two binaries
    * `WANDA_BRIDGE_ACCESS` `read` (the default), `edit` or `work`
    * `WANDA_BRIDGE_POLICY` a policy file outside the tree (optional)

  With `work`, every tool runs in a guest that Nomad keeps (`Wanda.Guests`), with the work tree
  mounted at `/work`. These say how to reach that Nomad, and are not read for `read` and `edit`:

    * `WANDA_NOMAD_TOKEN` the token
    * `WANDA_NOMAD_CACERT`, `WANDA_NOMAD_CLIENT_CERT` and `WANDA_NOMAD_CLIENT_KEY` the files of
      TLS on both sides, outside the tree
    * `WANDA_NOMAD_ADDR` an https address of this machine (`https://127.0.0.1:4646`)
    * `WANDA_BRIDGE_KERNEL` the guest kernel, `linux` (the default) or `asterinas`
    * `WANDA_BRIDGE_NOMAD` the `nomad` program, outside the tree (`/usr/local/bin/nomad`)
  """

  alias Wanda.{Bridge, Core}

  @access %{"read" => :read, "edit" => :edit, "work" => :work}
  # The addresses of this machine, as `Wanda.Nomad` takes them.
  @local ["127.0.0.1", "::1"]
  @kernels ["linux", "asterinas"]
  # The connector's namespace and job in Nomad, and where its tree is mounted in the guest.
  @nomad_name "wanda-connector"
  @guest_tree "/work"

  @doc "Runs until the host or the socket fails, which stops the system with status 1."
  @spec run() :: no_return()
  def run do
    log_to_stderr()
    # A start that fails is told, not crashed on.
    Process.flag(:trap_exit, true)

    env = System.get_env()
    # The tools run as children of this system, and have no socket of theirs to be told of.
    Enum.each(~w(LISTEN_PID LISTEN_FDS LISTEN_FDNAMES), &System.delete_env/1)

    case start(env) do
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
      server =
        [bridge: Wanda.Bridge, access: config[:access]] ++ Keyword.take(config, [:path, :fd])

      children = [
        {Bridge, [name: Wanda.Bridge] ++ Keyword.drop(config, [:path, :fd])},
        {Bridge.Server, server}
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
         {:ok, listener} <- listener(env),
         {:ok, core} <- path(env, "WANDA_BRIDGE_CORE"),
         {:ok, executor} <- path(env, "WANDA_BRIDGE_EXECUTOR"),
         {:ok, access} <- access(Map.get(env, "WANDA_BRIDGE_ACCESS", "read")),
         {:ok, policy} <- policy(env),
         :ok <- check(File.dir?(tree), "WANDA_BRIDGE_TREE is not a directory"),
         :ok <- apart(tree, state, "WANDA_BRIDGE_STATE"),
         :ok <- apart(tree, listener[:path], "WANDA_BRIDGE_SOCKET"),
         :ok <- apart(tree, core, "WANDA_BRIDGE_CORE"),
         :ok <- apart(tree, executor, "WANDA_BRIDGE_EXECUTOR"),
         :ok <- apart(tree, policy, "WANDA_BRIDGE_POLICY"),
         {:ok, guests} <- guests(access, env, tree) do
      {:ok,
       [
         tree: tree,
         state: state,
         core: Core.command(core),
         executor: executor,
         access: access,
         policy: policy
       ] ++ listener ++ guests}
    end
  end

  defp path(env, name) do
    case Map.get(env, name, "") do
      "/" <> _rest = path -> {:ok, Path.expand(path)}
      "" -> {:error, "#{name} is not set"}
      _relative -> {:error, "#{name} must be an absolute path"}
    end
  end

  # The first handed-over descriptor is 3 (sd_listen_fds).
  defp listener(env) do
    if env["LISTEN_FDS"] == "1" and env["LISTEN_PID"] == System.pid() do
      {:ok, fd: 3}
    else
      with {:ok, socket} <- path(env, "WANDA_BRIDGE_SOCKET"), do: {:ok, path: socket}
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

  # Only `work` runs its tools in a guest.
  defp guests(:work, env, tree) do
    with {:ok, token} <- token(env),
         {:ok, cacert} <- outside(env, "WANDA_NOMAD_CACERT", tree),
         {:ok, cert} <- outside(env, "WANDA_NOMAD_CLIENT_CERT", tree),
         {:ok, key} <- outside(env, "WANDA_NOMAD_CLIENT_KEY", tree),
         {:ok, address} <-
           address(setting(env, "WANDA_NOMAD_ADDR", "https://127.0.0.1:4646")),
         {:ok, kernel} <- kernel(setting(env, "WANDA_BRIDGE_KERNEL", "linux")),
         cli = setting(env, "WANDA_BRIDGE_NOMAD", "/usr/local/bin/nomad"),
         {:ok, cli} <- outside(%{"WANDA_BRIDGE_NOMAD" => cli}, "WANDA_BRIDGE_NOMAD", tree) do
      nomad = [
        address: address,
        token: token,
        cacert: cacert,
        cert: cert,
        key: key,
        namespace: @nomad_name,
        job: @nomad_name
      ]

      {:ok, guests: [nomad: nomad, kernel: kernel, cli: cli, work: @guest_tree]}
    end
  end

  defp guests(_access, _env, _tree), do: {:ok, []}

  # A setting that is empty is one that is not given.
  defp setting(env, name, default) do
    case Map.get(env, name, "") do
      "" -> default
      value -> value
    end
  end

  defp token(env) do
    case Map.get(env, "WANDA_NOMAD_TOKEN", "") do
      "" -> {:error, "WANDA_NOMAD_TOKEN is not set"}
      token -> {:ok, token}
    end
  end

  # An absolute path apart from the tree.
  defp outside(env, name, tree) do
    with {:ok, path} <- path(env, name),
         :ok <- apart(tree, path, name),
         do: {:ok, path}
  end

  defp address(address) do
    case URI.parse(address) do
      %URI{scheme: "https", host: host, userinfo: nil, path: nil, query: nil, fragment: nil}
      when host in @local ->
        {:ok, address}

      _other ->
        {:error, "WANDA_NOMAD_ADDR must be an https address on 127.0.0.1 or ::1"}
    end
  end

  defp kernel(kernel) when kernel in @kernels, do: {:ok, kernel}
  defp kernel(_other), do: {:error, "WANDA_BRIDGE_KERNEL must be linux or asterinas"}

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
  @spec watch(pid()) :: no_return()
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
