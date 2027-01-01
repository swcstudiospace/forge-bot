# Origin: wanda
defmodule Wanda.Guests do
  @moduledoc """
  A guest for each session (SPEC section 11, docs/GUESTS.md).

  Nomad runs one job for each, and the host attaches an executor to it with `nomad alloc exec`,
  whose input and output carry the executor protocol. A guest is made when its session first needs
  one, is found again after the host has restarted, and lasts until it is discarded.

  Options: `name`, `nomad` (the options of `Wanda.Nomad.new/1`: a token and the certificates), `kernel` (the guest kernel, which
  the job file turns into a runtime), `cli` (the `nomad` program) and optionally `work`, the
  executor's work tree in the guest (`/alloc/data`), and `wait`, how many milliseconds a guest may
  take to start (60,000).

  A `work` other than `/alloc/data` is a tree that the job mounts in the guest. `discard/2` never
  empties it: it empties `/alloc/data` only.
  """

  use Supervisor

  alias Wanda.Guests.Keeper

  def start_link(opts),
    do: Supervisor.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @doc "The session's `Wanda.Guest`, made or found first if there is none."
  @spec ensure(atom(), String.t()) :: {:ok, pid()} | {:error, String.t()}
  def ensure(guests, session), do: ask(guests, key(session), :guest, 3)

  @doc """
  Ends the session's guest and empties its work tree. A session without a guest is left alone, and
  so is one whose guest has ended already: Nomad removes that tree when it collects the job.
  """
  @spec discard(atom(), String.t()) :: :ok | {:error, String.t()}
  def discard(guests, session), do: ask(guests, key(session), :discard, 3)

  @doc "What stands for a session in Nomad, whatever its id looks like."
  @spec key(String.t()) :: String.t()
  def key(session),
    do: "s" <> binary_part(Base.encode16(:crypto.hash(:sha256, session), case: :lower), 0, 32)

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)

    config = %{
      nomad: Wanda.Nomad.new(Keyword.fetch!(opts, :nomad)),
      kernel: Keyword.fetch!(opts, :kernel),
      cli: Keyword.fetch!(opts, :cli),
      work: Keyword.get(opts, :work, "/alloc/data"),
      wait: Keyword.get(opts, :wait, 60_000)
    }

    children = [
      {Registry, keys: :unique, name: registry(name), meta: [config: config]},
      {DynamicSupervisor, name: keepers(name)}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp registry(name), do: Module.concat(name, "Registry")
  defp keepers(name), do: Module.concat(name, "Keepers")

  # A keeper that is on its way out says nothing or `:gone`, and another is started.
  defp ask(_guests, _key, _what, 0), do: unavailable()

  defp ask(guests, key, what, tries) do
    registry = registry(guests)
    name = {:via, Registry, {registry, key}}

    # A discard at its longest finds where the guest runs, empties it, ends it and waits for Nomad
    # to see that: two waits and two commands of a minute each.
    with {:ok, config} <- config(registry),
         {:ok, keeper} <- keeper(guests, {Keeper, {name, config, key}}),
         answer when answer != :gone <- GenServer.call(keeper, what, 2 * config.wait + 150_000) do
      answer
    else
      # The pool is not running, or the keeper or its supervisor is on its way out.
      _gone -> ask(guests, key, what, tries - 1)
    end
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] ->
      ask(guests, key, what, tries - 1)

    :exit, _reason ->
      unavailable()
  end

  # A registry that is not there, as while the pool starts again, raises instead of answering.
  defp config(registry) do
    Registry.meta(registry, :config)
  rescue
    ArgumentError -> :error
  end

  defp keeper(guests, child) do
    case DynamicSupervisor.start_child(keepers(guests), child) do
      {:error, {:already_started, pid}} -> {:ok, pid}
      started -> started
    end
  end

  defp unavailable, do: {:error, "the guest is not available"}
end
