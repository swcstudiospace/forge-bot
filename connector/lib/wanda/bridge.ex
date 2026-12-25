# Origin: wanda
defmodule Wanda.Bridge do
  @moduledoc """
  Wanda's tools for a model that drives them from outside, such as Claude (SPEC section 13.3: the
  loop is the model's, and Wanda serves the tools).

  Each call is one input of one Wanda session and one turn of its core, so it is decided by the
  core's policy, journalled before it runs and never run twice. A call runs only while the caller
  that made it still waits: after a restart, a cancel or a deadline it is not run.

  `access` says which tools there are at all: `:read` has the ones that only read, `:edit` adds
  the ones that change files, and `:work` adds commands and jobs, whose approval step is then left
  to the caller. A policy file may narrow any of them further.

  Options: `name`, `state` (the directory of the sessions), `tree` (the work tree), `core` (from
  `Wanda.Core.command/1`), `executor` (the binary), `access`, `policy` (a file for
  `Wanda.Policy.JsonFile`, or nil), `max_journal_bytes`, `rotate_at_bytes` and `call_timeout_ms`.
  """

  use Supervisor

  alias Wanda.Bridge.Calls
  alias Wanda.Executor.Guest, as: Tools

  # The classes of tools that each access has. `:work` has every tool.
  @access %{read: ~w(read), edit: ~w(read write), work: :all}

  # A journal is read whole when a session starts and at each call, so a session is left for a new
  # one well before it is full.
  @max_journal_bytes 67_108_864
  @rotate_at_bytes 33_554_432
  # The longest that a command or a wait may take, and then the longest a call is waited for.
  @max_wait_ms 240_000
  @call_timeout_ms 270_000

  @type access :: :read | :edit | :work
  @type result :: %{required(String.t()) => term()}

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @doc "The declarations of the tools that `access` gives."
  @spec tools(access()) :: [map()]
  def tools(access) do
    # A change to a file stays in the work tree. A command is only there in `:work`, where the
    # caller asks its own user before it calls.
    all = Tools.tools(edit: "allow", shell: "allow")

    case Map.fetch!(@access, access) do
      :all -> all
      # What reads a job is of no use where none can be started.
      classes -> Enum.filter(all, &(&1["class"] in classes and not job?(&1)))
    end
  end

  defp job?(%{"name" => name}), do: String.starts_with?(name, "job_")

  @doc """
  Makes one call and waits for what it comes to. `ref` names it, for `cancel/2`. The result has
  `ok`, `status` and `content`, and `why` or `notice` where there is something to say.
  """
  @spec call(atom(), term(), String.t(), map()) :: result()
  def call(bridge, ref, name, args),
    do: GenServer.call(calls(bridge), {:call, ref, name, args}, :infinity)

  @doc """
  As `call/4`, without waiting: the answer comes as a message, which `:gen_server.check_response/3`
  reads, under `label`. A later request of the same process, such as its cancel, is taken after it.
  """
  @spec send_call(atom(), term(), String.t(), term(), term(), :gen_server.request_id_collection()) ::
          :gen_server.request_id_collection()
  def send_call(bridge, ref, name, args, label, requests),
    do: :gen_server.send_request(calls(bridge), {:call, ref, name, args}, label, requests)

  @doc "Ends a call: one that is waiting is never run, and one that is running is stopped."
  @spec cancel(atom(), term()) :: :ok
  def cancel(bridge, ref), do: GenServer.call(calls(bridge), {:cancel, ref}, :infinity)

  @spec status(atom()) :: map()
  def status(bridge), do: GenServer.call(calls(bridge), :status, :infinity)

  @doc false
  def calls(bridge), do: Module.concat(bridge, Calls)

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    access = Keyword.fetch!(opts, :access)
    state = Keyword.fetch!(opts, :state)
    core = Keyword.fetch!(opts, :core)
    guest = Module.concat(name, Guest)
    host = Module.concat(name, Host)
    File.mkdir_p!(state)
    # The journals hold what the tools returned, which is for this user only.
    File.chmod!(state, 0o700)

    policy =
      case Keyword.get(opts, :policy) do
        nil -> nil
        path -> {Wanda.Policy.JsonFile, path}
      end

    max_journal = Keyword.get(opts, :max_journal_bytes, @max_journal_bytes)

    children = [
      {Wanda.Guest,
       executor: Keyword.fetch!(opts, :executor), root: Keyword.fetch!(opts, :tree), name: guest},
      {Calls,
       name: calls(name),
       host: host,
       state: state,
       access: access,
       tools: tools(access),
       rotate_at_bytes: Keyword.get(opts, :rotate_at_bytes, @rotate_at_bytes),
       call_timeout_ms: Keyword.get(opts, :call_timeout_ms, @call_timeout_ms),
       max_wait_ms: @max_wait_ms},
      {Wanda.Host,
       name: host,
       root: state,
       core: core,
       tools: tools(access),
       provider: {Wanda.Bridge.Provider, calls(name)},
       executor:
         {Wanda.Bridge.Executor, guest: guest, core: core, tree: Keyword.fetch!(opts, :tree)},
       policy: policy,
       max_journal_bytes: max_journal}
    ]

    # What waits in `Calls` and what the host runs for it are only of use together.
    Supervisor.init(children, strategy: :one_for_all)
  end
end
