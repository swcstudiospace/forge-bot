# Origin: wanda
defmodule Wanda.Bridge do
  @moduledoc """
  Wanda's tools for a model that drives them from outside, such as Claude (SPEC section 13.3: the
  loop is the model's, and Wanda serves the tools).

  Each call is one input of one Wanda session and one turn of its core, so it is decided by the
  core's policy, journalled before it runs and never run twice. A call runs only while the caller
  that made it still waits: after a restart, a cancel or a deadline it is not run. A call with a
  `call_id` is the exception to the first part: it goes on when its caller has gone, and asking
  again with the same id gives what it came to without running it again (`Wanda.Bridge.Calls`).

  `access` says which tools there are at all: `:read` has the ones that only read, `:edit` adds
  the ones that change files, and `:work` adds commands and jobs, whose approval step is then left
  to the caller. A policy file may narrow any of them further. What it marks `ask` waits for the
  owner (`Wanda.Bridge.Approvals`) and is refused if nobody answers.

  Tasks that others leave for the model (`Wanda.Bridge.Tasks`) are kept with the sessions, and the
  calls of a task are journalled in a session of its own.

  The tools run in an executor on this machine, or with `guests` in a guest machine
  (`Wanda.Guests`, docs/GUESTS.md) that mounts the work tree, so that what a command does stays in
  there. A bridge has one guest, for every call and every one of its sessions. The guest is made
  when a call first needs it, and found again after a restart.

  Options: `name`, `state` (the directory of the sessions), `tree` (the work tree), `core` (from
  `Wanda.Core.command/1`), `executor` (the binary, unless `guests` is given), `guests` (the options
  of `Wanda.Guests` without `name`, where `work` is where the guest mounts `tree`), `access`,
  `policy` (a file for `Wanda.Policy.JsonFile`, or nil), `max_journal_bytes`, `rotate_at_bytes` and
  `call_timeout_ms`.
  """

  use Supervisor

  alias Wanda.Bridge.{Approvals, Calls, Tasks}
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

  Options: `call_id`, under which the call is run once, and `task`, the taken task that it is for.
  """
  @spec call(atom(), term(), String.t(), map(), keyword()) :: result()
  def call(bridge, ref, name, args, opts \\ []),
    do: GenServer.call(calls(bridge), request(ref, name, args, opts), :infinity)

  @doc """
  As `call/5`, without waiting: the answer comes as a message, which `:gen_server.check_response/3`
  reads, under `label`. A later request of the same process, such as its cancel, is taken after it.
  """
  @spec send_call(
          atom(),
          term(),
          String.t(),
          term(),
          term(),
          :gen_server.request_id_collection(),
          keyword()
        ) :: :gen_server.request_id_collection()
  def send_call(bridge, ref, name, args, label, requests, opts \\ []),
    do: :gen_server.send_request(calls(bridge), request(ref, name, args, opts), label, requests)

  defp request(ref, name, args, opts),
    do: {:call, ref, name, args, opts[:call_id], opts[:task]}

  @doc "Ends a call: one that is waiting is never run, and one that is running is stopped."
  @spec cancel(atom(), term()) :: :ok
  def cancel(bridge, ref), do: GenServer.call(calls(bridge), {:cancel, ref}, :infinity)

  @spec status(atom()) :: map()
  def status(bridge), do: GenServer.call(calls(bridge), :status, :infinity)

  @doc "Queues a task, as `Wanda.Bridge.Tasks.create/2`."
  def task_create(bridge, attrs), do: Tasks.create(tasks(bridge), attrs)

  def task_get(bridge, id), do: Tasks.get(tasks(bridge), id)

  def task_list(bridge), do: Tasks.list(tasks(bridge))

  def task_take(bridge, id), do: Tasks.take(tasks(bridge), id)

  @doc "Finishes a task, as `Wanda.Bridge.Tasks.report/4`, and stops its session."
  def task_report(bridge, id, status, report) do
    with {:ok, task} <- Tasks.report(tasks(bridge), id, status, report) do
      :ok = Calls.reported(calls(bridge), task["id"])
      {:ok, task}
    end
  end

  @doc "The calls that wait for the owner, each with the task of the call that runs, or nil."
  @spec approvals(atom()) :: [map()]
  def approvals(bridge) do
    case Approvals.list(approver(bridge)) do
      [] ->
        []

      pending ->
        task = Calls.running_task(calls(bridge))
        Enum.map(pending, &Map.put(&1, "task", task))
    end
  end

  @doc "Allows or refuses a call that waits, as `Wanda.Bridge.Approvals.answer/3`."
  def approve(bridge, approval, allow), do: Approvals.answer(approver(bridge), approval, allow)

  @doc false
  def calls(bridge), do: Module.concat(bridge, Calls)

  defp tasks(bridge), do: Module.concat(bridge, "Tasks")
  defp approver(bridge), do: Module.concat(bridge, "Approvals")

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    access = Keyword.fetch!(opts, :access)
    state = Keyword.fetch!(opts, :state)
    core = Keyword.fetch!(opts, :core)
    tree = Keyword.fetch!(opts, :tree)
    host = Module.concat(name, Host)
    {runs_tools, placed} = tool_place(opts, name, tree)
    File.mkdir_p!(state)
    # The journals hold what the tools returned, which is for this user only.
    File.chmod!(state, 0o700)

    # When the running call's command must have ended, in monotonic milliseconds: what a call waits
    # for the owner's approval comes out of its command's time.
    ends = :atomics.new(1, signed: true)

    policy =
      case Keyword.get(opts, :policy) do
        nil -> nil
        path -> {Wanda.Policy.JsonFile, path}
      end

    max_journal = Keyword.get(opts, :max_journal_bytes, @max_journal_bytes)

    children = [
      runs_tools,
      {Tasks, name: tasks(name), root: state},
      {Approvals, name: approver(name)},
      {Calls,
       name: calls(name),
       host: host,
       state: state,
       access: access,
       tools: tools(access),
       tasks: tasks(name),
       approvals: approver(name),
       ends: ends,
       rotate_at_bytes: Keyword.get(opts, :rotate_at_bytes, @rotate_at_bytes),
       call_timeout_ms: Keyword.get(opts, :call_timeout_ms, @call_timeout_ms),
       max_wait_ms: @max_wait_ms},
      # A wait for the owner is ended by the call's own deadline, which says that nobody approved.
      {Wanda.Host,
       name: host,
       root: state,
       core: core,
       tools: tools(access),
       provider: {Wanda.Bridge.Provider, calls(name)},
       executor: {Wanda.Bridge.Executor, [core: core, tree: tree, ends: ends] ++ placed},
       policy: policy,
       approver: {Approvals, approver(name)},
       max_journal_bytes: max_journal},
      # Once the host is there, and before the bridge takes a call.
      %{id: :end_left, start: {Calls, :end_left, [calls(name)]}}
    ]

    # What waits in `Calls` and what the host runs for it are only of use together.
    Supervisor.init(children, strategy: :one_for_all)
  end

  # The child that the tools run in, and the option that tells the tools where it is.
  defp tool_place(opts, name, tree) do
    case Keyword.fetch(opts, :guests) do
      {:ok, guests} ->
        pool = Module.concat(name, Guests)
        {{Wanda.Guests, Keyword.put(guests, :name, pool)}, guests: pool}

      :error ->
        guest = Module.concat(name, Guest)
        executor = Keyword.fetch!(opts, :executor)
        {{Wanda.Guest, executor: executor, root: tree, name: guest}, guest: guest}
    end
  end
end
