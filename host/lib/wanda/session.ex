# Origin: wanda
defmodule Wanda.Session do
  @moduledoc """
  One session: its journal, the core that runs its turn and the work that the core asks for.

  Every state change that matters is durable before anything acts on it. An input is journalled
  before it is acknowledged, the rows of a reply before the core is told that it has them, and the
  start of a call before the call runs. So a session that dies at any point is taken up again from
  its journal by the next process, which loses no input and runs no tool call twice. Hooks and
  approvals are not journalled before they run: after a crash they run again, so a hook's side
  effect can happen twice and an operator can be asked twice.

  Every task that the core asks for has a time limit (`timeouts`, see `Wanda.Host`). One that runs
  out is killed and counts as failed.

  A session that dies is restarted by its `Wanda.Warden`.
  """

  use GenServer, restart: :temporary

  alias Wanda.{Clarify, Core, Journal, Lease, Policy, Projection}

  require Logger

  @tool_fields ~w(name class decision interruptible ends_turn required)
  @clarify "clarify"
  # The core holds at most this many inputs. The rest wait here.
  @core_queue 256
  @max_calls 128
  @max_args 524_288
  # The most that one reply's text or one call's content may take in the journal.
  @max_kept 4_194_304
  @max_name 128
  @points %{"before_model" => :before_model, "before_tool" => :before_tool, "stop" => :stop}

  defstruct [
    :id,
    :config,
    :journal,
    :lease,
    :warden,
    :projection,
    :core,
    :reply,
    working: false,
    tasks: %{},
    timers: %{},
    emits: %{},
    sent: MapSet.new()
  ]

  @doc false
  def start_link({config, id, warden}),
    do: GenServer.start_link(__MODULE__, {config, id, warden})

  @impl true
  def init({config, id, warden}) do
    Process.flag(:trap_exit, true)
    dir = Path.join(config.root, id)

    with {:ok, _config} <- validate_timeouts(config),
         {:ok, lease} <- Lease.acquire(dir),
         {:ok, journal, commits} <- Journal.open(dir, lease),
         {:ok, projection} <- Projection.load(commits) do
      state = %__MODULE__{
        id: id,
        config: config,
        journal: journal,
        lease: lease,
        warden: warden,
        projection: projection
      }

      cond do
        state.projection.gave_up ->
          {:stop, :gave_up}

        state.projection.failures > config.max_failures ->
          commit(state, [%{"kind" => "gave_up"}])
          {:stop, :gave_up}

        true ->
          # Time that this process has lived, whatever it was doing.
          Process.send_after(self(), :stable, config.stable_ms)
          {:ok, state, {:continue, :work}}
      end
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:work, state), do: {:noreply, work(state)}

  @impl true
  def handle_call({:input, input, size}, from, state) do
    cond do
      # A retry (queued or already admitted) with the same id/lane/source/content: the model
      # must not see it twice. The same id with different content is refused, not dropped.
      duplicate_input(state, input) == :same ->
        {:reply, :ok, state}

      duplicate_input(state, input) == :different ->
        {:reply, {:error, :duplicate_id}, state}

      state.journal.size + size > state.config.max_journal_bytes ->
        {:reply, {:error, :journal_full}, state}

      true ->
        accept(input, from, state)
    end
  end

  # Deltas and output are calls, so that a chatty task waits (boundedly) for the session instead
  # of filling its mailbox. Only the task that owns the emit ref, still running, is passed on:
  # a finished task's reused pid cannot broadcast, since its ref was dropped when it finished.
  def handle_call({:delta, emit_ref, delta}, {pid, _tag}, state) do
    reply =
      case state.emits do
        %{^emit_ref => {^pid, :model, _meta}} ->
          broadcast(state, {:delta, delta})
          :ok

        _other ->
          {:error, :dropped}
      end

    {:reply, reply, state}
  end

  def handle_call({:output, emit_ref, output}, {pid, _tag}, state) do
    reply =
      case state.emits do
        %{^emit_ref => {^pid, :tool, id}} ->
          broadcast(state, {:output, id, output})
          :ok

        _other ->
          {:error, :dropped}
      end

    {:reply, reply, state}
  end

  def handle_call(:cancel, _from, %{core: nil} = state), do: {:reply, :ok, state}

  def handle_call(:cancel, _from, state) do
    # What was running is killed first, so that nothing goes on after the turn is cancelled.
    state = state |> stop_tasks() |> drive([{"cancel", %{}}]) |> settle()
    {:reply, :ok, state}
  end

  def handle_call({:mode, mode}, _from, %{projection: %{mode: mode}} = state),
    do: {:reply, :ok, state}

  # Durable before it holds, so that a session that dies comes back in the same mode.
  def handle_call({:mode, mode}, _from, state) do
    state = commit(state, [%{"kind" => "mode", "mode" => mode}])
    state = drive(state, [{"mode", %{"mode" => mode}}])
    state = if mode == "plan", do: refuse_approvals(state), else: state
    {:reply, :ok, settle(state)}
  end

  def handle_call(:suspend, _from, %{projection: %{suspended: true}} = state),
    do: {:reply, :ok, state}

  def handle_call(:suspend, _from, state),
    do: {:reply, :ok, commit(state, [%{"kind" => "suspended"}])}

  def handle_call(:resume, _from, %{projection: %{suspended: false}} = state),
    do: {:reply, :ok, state}

  def handle_call(:resume, _from, state) do
    state = commit(state, [%{"kind" => "resumed"}])
    {:reply, :ok, if(is_nil(state.core), do: work(state), else: state)}
  end

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> finished(ref, result) |> settle()}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.tasks, ref),
      do: {:noreply, state |> finished(ref, :crashed) |> settle()}

  def handle_info({:task_timeout, ref}, state) when is_map_key(state.tasks, ref) do
    {kind, _meta, task, _emit_ref} = Map.fetch!(state.tasks, ref)

    # An answer that came in as the time ran out is kept as it is, error included.
    # The timeout wording applies only when shutdown had to kill an unanswered task.
    result =
      case Task.shutdown(task, :brutal_kill) do
        {:ok, result} ->
          result

        _unanswered ->
          Logger.warning("session #{state.id}: a #{kind} task ran out of time")
          {:error, late(state, kind, meta)}
      end

    {:noreply, state |> finished(ref, result) |> settle()}
  end

  def handle_info(:stable, state) do
    state =
      if state.projection.failures > 0,
        do: commit(state, [%{"kind" => "stable"}]),
        else: state

    send(state.warden, {:stable, self()})
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{core: %{port: port}} = state),
    do: {:stop, {:core_exit, status}, %{state | core: nil}}

  # The exits of tasks and of closed ports, and timers that no longer matter.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    # A stop that was asked for is not a failure. The open turn is taken up by the next process.
    if reason in [:normal, :shutdown] do
      state = rest(state)
      Journal.close(state.journal)
      Lease.release(state.lease)
    end
  end

  # The input is durable before the caller hears of it.
  defp accept(input, from, state) do
    state = commit(state, [Map.put(input, "kind", "accepted")])
    # The input is durable: the caller need not wait for what follows from it.
    GenServer.reply(from, :ok)

    state =
      cond do
        is_nil(state.core) -> work(state)
        room?(state, input["id"]) -> state |> send_input(input) |> settle()
        true -> state
      end

    {:noreply, state}
  end

  # With no core running: takes up what the journal still holds, or comes to rest.
  defp work(%{core: nil} = state) do
    case Projection.next(state.projection, state.config.ends_turn) do
      :idle ->
        rest(state)

      {:close, reason} ->
        state |> end_turn(reason) |> work()

      {:open, resume, unfinished} ->
        state |> busy() |> open_turn(resume, unfinished) |> settle()
    end
  end

  # A turn that ended leaves the session free to take up what is queued.
  defp settle(%{core: nil} = state), do: work(state)
  defp settle(state), do: state

  defp open_turn(state, resume, unfinished) do
    state = ensure_turn(state)
    turn = state.projection.turn
    queued = Enum.take(state.projection.queue, @core_queue)

    case Core.open(state.config.core, turn.run_id) do
      {:ok, core} ->
        send_open(state, core, turn, queued, resume, unfinished)

      # No core can be started here, which is no fault of the session: it is not given up for it.
      # The queue waits for the next input.
      {:error, reason} when unfinished == [] ->
        Logger.error("session #{state.id}: the core cannot be started: #{inspect(reason)}")
        end_turn(state, "incomplete_response")

      # Calls without a result have to be settled by a core, so this is tried again.
      {:error, reason} ->
        exit({:core, reason})
    end
  end

  # The policy file is re-checked at each turn: a symlink swapped after start must not
  # let the host read rules from inside the work tree. If it no longer resolves outside,
  # every tool is denied for this turn without reading the file.
  defp tools_for_turn(state) do
    tools =
      if Wanda.Host.policy_allowed?(state.config) do
        Policy.apply_to(state.config.tools, state.config.policy)
      else
        Logger.error("session #{state.id}: the policy file no longer resolves outside the work tree, so every tool is denied")
        Enum.map(state.config.tools, &Map.put(&1, "decision", "deny"))
      end

    Enum.map(tools, &Map.take(&1, @tool_fields))
  end

  defp send_open(state, core, turn, queued, resume, unfinished) do
    open = %{
      # What the core takes of a tool, as the operator's rules have it. The rest is for the model.
      "tools" =>
        tools_for_turn(state),
      "mode" => state.projection.mode,
      # A turn that is taken up again keeps its limit, but may always answer once.
      "max_model_calls" => max(state.config.max_model_calls - turn.replies, 1),
      "hooks" => state.config.hook_points,
      "unfinished" => unfinished,
      "queued" => Enum.map(queued, &Map.take(&1, ["id", "lane", "source"])),
      "resume" => resume,
      "on_result" => Projection.on_result?(state.projection)
    }

    drive(
      %{state | core: core, sent: MapSet.new(queued, & &1["id"])},
      [{"open", open}]
    )
  end

  defp ensure_turn(%{projection: %{turn: nil, turns: turns}} = state),
    do: commit(state, [%{"kind" => "turn_started", "run_id" => "#{state.id}.#{turns + 1}"}])

  defp ensure_turn(state), do: state

  defp end_turn(state, reason) do
    # The core writes the closing note itself. A turn that is closed without a core needs it too.
    note =
      if Projection.on_result?(state.projection),
        do: [%{"kind" => "note", "reason" => reason}],
        else: []

    state = commit(state, note ++ [%{"kind" => "turn_ended", "reason" => reason}])
    broadcast(state, {:turn_ended, reason})
    state
  end

  # Each process records its own attempt, so that attempts which die are counted.
  defp busy(%{working: true} = state), do: state

  defp busy(state), do: commit(%{state | working: true}, [%{"kind" => "busy"}])

  defp rest(%{working: true} = state),
    do: commit(%{state | working: false}, [%{"kind" => "rest"}])

  defp rest(state), do: state

  # Gives the core each event in turn, and carries out what it answers. What an effect leads to at
  # once, such as the acknowledgement of a commit, is queued behind the events already waiting.
  defp drive(state, []), do: state
  defp drive(%{core: nil} = state, _events), do: state

  defp drive(state, [{type, body} | events]) do
    case Core.step(state.core, type, body) do
      {:ok, [%{type: "error", body: %{"reason" => reason}}], core}
      when type in ["model.done", "hook.result"] and
             reason in ["invalid_event", "invalid_json"] ->
        refused(%{state | core: core}, type, body, reason, events)

      {:ok, effects, core} ->
        {state, more} =
          Enum.reduce(effects, {%{state | core: core}, []}, fn effect, {state, more} ->
            {state, next} = effect(effect.type, effect.body, state)
            {state, more ++ next}
          end)

        drive(state, events ++ more)

      {:error, reason} ->
        exit({:core, reason})
    end
  end

  # What a model or a hook wrote can be past the core's limits, such as arguments nested too deep.
  # The core changes nothing when it refuses, so the step is answered as failed.
  defp refused(state, "model.done", _body, reason, events) do
    Logger.warning("session #{state.id}: the core refused the model's reply: #{reason}")
    drive(%{state | reply: nil}, [{"model.error", %{}} | events])
  end

  defp refused(state, "hook.result", body, _reason, events) do
    stop = body |> Map.take(["id"]) |> Map.put("stop", true)
    drive(state, [{"hook.result", stop} | events])
  end

  defp effect("journal.append", %{"n" => n, "rows" => rows}, state) do
    state = commit(state, Enum.map(rows, &journalled(&1, state)))
    admitted = for %{"row" => "input", "id" => id} <- rows, into: MapSet.new(), do: id
    state = %{state | sent: MapSet.difference(state.sent, admitted)}
    {state, more} = top_up(state)
    {state, [{"journal.ack", %{"n" => n}} | more]}
  end

  defp effect("model.request", %{"nudge" => nudge}, state) do
    %{provider: {provider, opts}} = state.config
    # Only the reversed message list, not the whole projection, is retained by the task.
    context = Projection.context(state.projection)
    session = self()
    emit_ref = make_ref()

    emit = fn delta -> emit_call(session, {:delta, emit_ref, delta}, emit_timeout(state.config, :model)) end

    work = fn -> provider.reply(context, nudge, emit, opts) end
    {start_task(state, :model, nil, work, emit_ref), []}
  end

  # Backpressure: an emitting provider/executor waits until the session has taken the piece.
  # The wait is capped at 32 s, never the owning task's whole timeout (up to 30 min or
  # :infinity): while the session is busy in a core step (at most 30 s) or suspended its
  # task-timeout handler cannot run, so a long wait would tie the task up indefinitely and
  # a piece queued behind core steps is dropped as {:error, :dropped} instead of held.
  @emit_ms 32_000

  defp emit_timeout(config, kind) do
    case Map.get(config.timeouts, kind) do
      within when is_integer(within) and within > 0 -> min(within, @emit_ms)
      _other -> @emit_ms
    end
  end

  defp emit_call(session, message, timeout) do
    GenServer.call(session, message, timeout)
  catch
    # Compat (F-89): the pre-dropped contract returned :ok unconditionally, and
    # executors matching only :ok must not crash on a busy/suspended session.
    # A timeout therefore still answers :ok (the piece is lost); only a session
    # that is gone answers {:error, :dropped}.
    :exit, {:timeout, _call} -> :ok
    :exit, {:noproc, _call} -> {:error, :dropped}
    :exit, _reason -> {:error, :dropped}
  end

  defp effect("tool.execute", %{"calls" => calls}, state) do
    # Durable before anything runs: after a crash these calls are never run again.
    state = commit(state, Enum.map(calls, &%{"kind" => "started", "id" => &1["id"]}))
    {Enum.reduce(calls, state, &execute/2), []}
  end

  defp effect("tool.interrupt", %{"id" => id}, state) do
    for {_ref, {:tool, ^id, task, _emit_ref}} <- state.tasks,
        do: send(task.pid, {:wanda_interrupt, id})

    case Enum.find(state.tasks, &match?({_ref, {:question, ^id, _task, _emit_ref}}, &1)) do
      nil -> {state, []}
      {ref, {:question, _id, task, emit_ref}} -> set_aside(state, ref, id, task, emit_ref)
    end
  end

  defp effect("approval.request", call, state) do
    %{approver: {approver, opts}} = state.config
    request = request(call)

    {start_task(state, :approval, call["id"], fn -> approver.approve?(request, opts) end), []}
  end

  defp effect("hook.invoke", %{"point" => point} = body, state) do
    %{hooks: {hooks, opts}} = state.config
    call = if point == "before_tool", do: request(body)
    point = Map.fetch!(@points, point)
    meta = {point, body["id"]}
    {start_task(state, :hook, meta, fn -> hooks.invoke(point, call, opts) end), []}
  end

  defp effect("turn.end", %{"reason" => reason}, state) do
    state = state |> stop_tasks() |> end_turn(reason)
    Core.close(state.core)
    {%{state | core: nil, reply: nil, sent: MapSet.new()}, []}
  end

  # The core has its own copy of the queue's limit. The input stays here and goes with a later turn.
  defp effect("error", %{"reason" => "queue_full"}, state), do: {state, []}

  defp effect("error", %{"reason" => reason}, _state), do: exit({:core_refused, reason})
  defp effect("event.emit", _body, state), do: {state, []}

  # `clarify` is the host's own tool: the operator answers it, and the executor never sees it.
  defp execute(%{"name" => @clarify} = call, state) do
    request = request(call)
    session = state.id
    questioner = state.config.questioner
    start_task(state, :question, call["id"], fn -> Clarify.run(request, session, questioner) end)
  end

  defp execute(call, %{config: %{executor: {executor, opts}}} = state) do
    request = call |> request() |> Map.put(:session, state.id)
    session = self()
    emit_ref = make_ref()
    # Only the reversed message list, not the whole projection, is retained by the task.
    # executor.context/3 (the slow scan) still runs in the task, never in the session.
    context = Projection.context(state.projection)
    emit = fn output -> emit_call(session, {:output, emit_ref, output}, emit_timeout(state.config, :tool)) end

    start_task(state, :tool, call["id"], fn ->
      request =
        if Code.ensure_loaded?(executor) and function_exported?(executor, :context, 3),
          do: Map.put(request, :context, executor.context(request, context, opts)),
          else: request

      executor.run(request, emit, opts)
    end, emit_ref)
  end

  # A question is a pure wait, which steering ends. An answer that came first is kept.
  defp set_aside(state, ref, id, task, emit_ref) do
    result =
      case Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _unanswered -> {:error, "set aside: a new message arrived before an answer"}
      end

    answered(state |> drop_task(ref, emit_ref), id, result)
  end

  # Plan mode refuses what only an approval would have let run.
  defp refuse_approvals(state) do
    state.tasks
    |> Enum.filter(fn
      {_ref, {:approval, id, _task, _emit_ref}} -> not reading?(state, id)
      _other -> false
    end)
    |> Enum.reduce(state, fn {ref, {:approval, id, task, emit_ref}}, state ->
      # An earlier refusal may have ended the turn, and the rest with it.
      if is_map_key(state.tasks, ref) do
        Task.shutdown(task, :brutal_kill)
        finished(:approval, id, false, drop_task(state, ref, emit_ref))
      else
        state
      end
    end)
  end

  # Every batch of the current turn classifies a call (kept in turn.calls by
  # Projection): a hook/approval or a call from an earlier batch of this turn
  # is found, while a stale call from an earlier turn cannot decide this one.
  defp called(state, id) do
    case state.projection.turn do
      %{calls: calls} when is_map(calls) ->
        Map.get(calls, id) ||
          case state.projection.turn do
            %{batch: batch} when is_list(batch) ->
              Enum.find_value(batch, &(&1["id"] == id && &1["name"]))

            _none ->
              nil
          end

      %{batch: batch} when is_list(batch) ->
        Enum.find_value(batch, &(&1["id"] == id && &1["name"]))

      _none ->
        nil
    end
  end

  defp reading?(state, id) do
    name = called(state, id)

    is_binary(name) and
      Enum.any?(state.config.tools, &match?(%{"name" => ^name, "class" => "read"}, &1))
  end

  # :same / :different for an id already queued or admitted in the current turn, else :new.
  # With no turn running, the immediately preceding turn's admitted inputs still
  # count (Projection.last_turn_inputs, cleared when the next turn starts): a
  # retry after `interrupted` must not be journalled and delivered twice. Once
  # a new turn has started, its inputs are empty and the id may be reused.
  defp duplicate_input(state, %{"id" => id} = input) do
    queued = Enum.find(state.projection.queue, &(&1["id"] == id))

    admitted =
      case state.projection.turn do
        %{inputs: inputs} -> Enum.find(inputs, &(&1["id"] == id))
        _none -> Enum.find(state.projection.last_turn_inputs, &(&1["id"] == id))
      end

    # Both retained entries count: a queued match must not mask an admitted entry
    # that differs (or lacks a field), which would misclassify the retry as :same.
    existing = Enum.reject([queued, admitted], &is_nil/1)

    # Fail closed: every field must be present in each retained entry to call a retry
    # :same. An admitted message from an older journal may lack lane/source; treating
    # absent fields as matching would silently drop a same-id input that differs there.
    fields = ["id", "lane", "source", "content"]

    cond do
      existing == [] -> :new
      Enum.all?(existing, fn entry ->
        Enum.all?(fields, &Map.has_key?(entry, &1)) and
          Map.take(entry, fields) == Map.take(input, fields)
      end) -> :same
      true -> :different
    end
  end

  # The calls of a model reply, or of a hook, as the callbacks see them.
  defp request(%{"id" => id, "name" => name, "args" => args}),
    do: %{id: id, name: name, args: args}

  # A row of the core. Content is not written again: the journal already has an input's from when
  # it was accepted and a result's from when its call answered. A reply's text goes with its row.
  defp journalled(%{"row" => "assistant"} = row, state),
    do: row |> entry() |> Map.merge(state.reply || %{"text" => "", "stop" => "other"})

  defp journalled(row, _state), do: entry(row)

  defp entry(row) do
    {kind, fields} = Map.pop!(row, "row")
    Map.put(fields, "kind", kind)
  end

  defp room?(state, id),
    do: MapSet.member?(state.sent, id) or MapSet.size(state.sent) < @core_queue

  defp send_input(state, input) do
    drive(%{state | sent: MapSet.put(state.sent, input["id"])}, [input_event(input)])
  end

  # Hands the core what it had no room for.
  defp top_up(state) do
    state.projection.queue
    |> Enum.reject(&MapSet.member?(state.sent, &1["id"]))
    |> Enum.take(@core_queue - MapSet.size(state.sent))
    |> Enum.reduce({state, []}, fn input, {state, events} ->
      {%{state | sent: MapSet.put(state.sent, input["id"])}, events ++ [input_event(input)]}
    end)
  end

  # The core only places the input. Its content stays in the journal.
  defp input_event(input),
    do: {"input", input |> Map.take(["id", "lane", "source"]) |> Map.put("content", "")}

  defp start_task(state, kind, meta, work, emit_ref \\ nil) do
    task = Task.async(work)

    # A missing or invalid timeout is a corrupt config (Host validates it at start), so
    # refuse loudly instead of silently masking it with a hard-coded fallback.
    within =
      case Map.fetch(state.config.timeouts, kind) do
        {:ok, :infinity} -> :infinity
        {:ok, value} when is_integer(value) and value in 1..86_400_000 -> value
        _other -> exit({:bad_timeout, kind})
      end

    timer =
      case within do
        :infinity -> nil
        within -> Process.send_after(self(), {:task_timeout, task.ref}, within)
      end

    timers = if timer, do: Map.put(state.timers, task.ref, timer), else: state.timers
    emits = if emit_ref, do: Map.put(state.emits, emit_ref, {task.pid, kind, meta}), else: state.emits

    %{
      state
      | tasks: Map.put(state.tasks, task.ref, {kind, meta, task, emit_ref}),
        timers: timers,
        emits: emits
    }
  end

  # A bad timeout is a corrupt config: refuse it at init ({:stop, _}), rather than
  # exit({:bad_timeout, _}) from start_task mid-turn on every task.
  defp validate_timeouts(%{timeouts: timeouts} = config) when is_map(timeouts) do
    bad =
      Enum.find([:model, :tool, :hook, :approval, :question], fn kind ->
        case Map.get(timeouts, kind) do
          :infinity -> false
          value when is_integer(value) and value in 1..86_400_000 -> false
          _other -> true
        end
      end)

    if bad, do: {:error, {:bad_timeout, bad}}, else: {:ok, config}
  end

  defp validate_timeouts(_config), do: {:error, {:bad_timeout, :timeouts}}

  defp late(_state, :model, _meta), do: "the provider did not answer in time"

  defp late(state, :tool, id) when is_binary(id) do
    if reading?(state, id),
      do: "the call did not finish in time",
      else: "the call did not finish in time, and may have had effects"
  end

  defp late(_state, :tool, _meta),
    do: "the call did not finish in time, and may have had effects"

  defp late(_state, _approval_or_hook, _meta), do: "no answer came in time"

  defp finished(state, ref, result) do
    {kind, meta, _task, emit_ref} = Map.fetch!(state.tasks, ref)
    finished(kind, meta, result, drop_task(state, ref, emit_ref))
  end

  defp finished(:model, _meta, {:ok, reply}, state) do
    case model_done(reply, state) do
      {:ok, body} ->
        state = %{state | reply: %{"text" => text_of(reply), "stop" => body["stop"]}}
        drive(state, [{"model.done", body}])

      {:error, message} ->
        model_failed(state, message)
    end
  end

  defp finished(:model, _meta, {:error, message}, state), do: model_failed(state, message)

  defp finished(:model, _meta, _crash, state),
    do: model_failed(state, "the provider failed")

  defp finished(kind, id, result, state) when kind in [:tool, :question] do
    {state, events} = answered(state, id, result)
    drive(state, events)
  end

  # A question that cannot be answered is a refusal.
  defp finished(:approval, id, answer, state),
    do: drive(state, [{"approval.answer", %{"id" => id, "approved" => answer == true}}])

  defp finished(:hook, {point, id}, answer, state) do
    body =
      case answer do
        :cont ->
          %{"stop" => false}

        {:cont, args} when point == :before_tool and is_map(args) ->
          if args_bytes([%{"args" => args}]) <= @max_args,
            do: %{"stop" => false, "args" => args},
            else: %{"stop" => true}

        _stop_or_failed ->
          %{"stop" => true}
      end

    # The core takes an answer about a call only under that call's id.
    body = if id, do: Map.put(body, "id", id), else: body
    drive(state, [{"hook.result", body}])
  end

  # Records what a call came to, and gives the event that tells the core.
  defp answered(state, id, result) do
    {ok, content} =
      case result do
        {:ok, content} -> {true, content}
        {:error, content} -> {false, content}
        _crashed -> {false, failed(state, id)}
      end

    {ok, content} =
      if kept?(state, content),
        do: {ok, content},
        else: {false, "the content of the call could not be kept"}

    state = commit(state, [%{"kind" => "outcome", "id" => id, "ok" => ok, "content" => content}])
    {state, [{"tool.result", %{"id" => id, "ok" => ok, "content" => ""}}]}
  end

  # What the model is told of a call whose task died. Only a tool that may write can have had
  # effects.
  defp failed(state, id) do
    cond do
      called(state, id) == @clarify -> "the question could not be put to the operator"
      reading?(state, id) -> "the tool failed"
      true -> "the executor failed, and the call may have had effects"
    end
  end

  defp model_failed(state, message) do
    Logger.warning("session #{state.id}: no reply from the model: #{inspect(message)}")
    drive(state, [{"model.error", %{}}])
  end

  # Whether the journal takes it: it has a JSON form, of a bounded size, and the session has room.
  defp kept?(state, content) do
    case json_size(content) do
      nil -> false
      size -> size <= @max_kept and state.journal.size + size <= state.config.max_journal_bytes
    end
  end

  defp json_size(content) do
    byte_size(JSON.encode!(content))
  rescue
    _error -> nil
  end

  # A call that is cut here may have had effects, which the core's row says.
  defp stop_tasks(state) do
    for {_ref, {_kind, _meta, task, _emit_ref}} <- state.tasks, do: Task.shutdown(task, :brutal_kill)
    for timer <- Map.values(state.timers), do: Process.cancel_timer(timer, async: true, info: false)
    %{state | tasks: %{}, timers: %{}, emits: %{}}
  end

  # Removes a task's registrations: its timeout timer (cancelled, not left to fire a day
  # later) and its emit ref (so a reused pid can no longer broadcast for it).
  defp drop_task(state, ref, emit_ref) do
    timers =
      case Map.pop(state.timers, ref) do
        {nil, timers} -> timers
        {timer, timers} -> Process.cancel_timer(timer, async: true, info: false); timers
      end

    # Remove exactly this task's emit ref (passed by the caller, never looked up by pid):
    # if its task entry was already removed, a pid lookup could drop a newer task's
    # registration after pid reuse, and skipping the delete would leak the ref.
    emits = if emit_ref, do: Map.delete(state.emits, emit_ref), else: state.emits
    %{state | tasks: Map.delete(state.tasks, ref), timers: timers, emits: emits}
  end

  # What the core takes of a reply. It gives each call an id of its own, so that no model can name
  # two calls alike, and refuses what the core would not read.
  defp model_done(%{stop: stop} = reply, state) do
    asked = Map.get(reply, :calls, [])

    with true <- is_list(asked) and Enum.all?(asked, &match?(%{name: _, args: _}, &1)),
         true <- is_binary(text_of(reply)),
         calls = identified(asked, state.projection.turn),
         true <- length(calls) <= @max_calls and args_bytes(calls) <= @max_args,
         true <- kept?(state, text_of(reply)) do
      {:ok, done_body(stop, text_of(reply), calls)}
    else
      false -> {:error, "a reply that the turn cannot take"}
    end
  end

  defp model_done(_reply, _state), do: {:error, "a reply without a stop reason"}

  defp identified(asked, turn) do
    for {%{name: name, args: args}, index} <- Enum.with_index(asked) do
      id = "#{turn.run_id}.#{turn.replies + 1}.#{index}"
      %{"id" => id, "name" => tool_name(name), "args" => args}
    end
  end

  # The core needs only to know whether there was text.
  defp done_body(stop, text, calls) do
    %{
      "stop" => if(stop in ["end", "tool_use", "length"], do: stop, else: "other"),
      "text" => if(text == "", do: "", else: "+"),
      "calls" => calls
    }
  end

  defp text_of(reply), do: Map.get(reply, :text) || ""

  # A name that the core cannot read is no tool's name.
  defp tool_name(name) do
    if is_binary(name) and String.valid?(name) and byte_size(name) in 1..@max_name and
         not String.match?(name, ~r/["\\\x00-\x1F]/),
       do: name,
       else: "invalid_tool_name"
  end

  defp args_bytes(calls) do
    Enum.reduce(calls, 0, fn %{"args" => args}, bytes ->
      bytes + byte_size(JSON.encode!(args))
    end)
  rescue
    # Arguments with no JSON form cannot be journalled.
    _error -> @max_args + 1
  end

  # A commit that fails ends the process: nothing may act on a state that is not durable.
  defp commit(state, entries) do
    state.config.tap.(:before_commit, entries, state)

    case Journal.commit(state.journal, entries) do
      {:ok, journal, commit} ->
        projection = Projection.apply_commit(state.projection, commit)
        state = %{state | journal: journal, projection: projection}
        state.config.tap.(:after_commit, entries, state)
        state

      {:error, reason} ->
        exit({:journal, reason})
    end
  end

  defp broadcast(state, message) do
    id = state.id

    Registry.dispatch(state.config.events, id, fn subscribers ->
      for {pid, _value} <- subscribers, do: send(pid, {:wanda, id, message})
    end)
  end
end
