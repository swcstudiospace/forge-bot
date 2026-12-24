# Origin: wanda
defmodule Wanda.Session do
  @moduledoc """
  One session: its journal, the core that runs its turn and the work that the core asks for.

  Every state change that matters is durable before anything acts on it. An input is journalled
  before it is acknowledged, the rows of a reply before the core is told that it has them, and the
  start of a call before the call runs. So a session that dies at any point is taken up again from
  its journal by the next process, which loses no input and runs no call twice.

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
    pending_hook: nil,
    tasks: %{},
    sent: MapSet.new()
  ]

  @doc false
  def start_link({config, id, warden}),
    do: GenServer.start_link(__MODULE__, {config, id, warden})

  @impl true
  def init({config, id, warden}) do
    Process.flag(:trap_exit, true)
    dir = Path.join(config.root, id)

    with {:ok, lease} <- Lease.acquire(dir),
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
  def handle_call({:input, input}, from, state) do
    if room_in_journal?(state, input["content"]),
      do: accept(input, from, state),
      else: {:reply, {:error, :journal_full}, state}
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

  def handle_call(:suspend, _from, state),
    do: {:reply, :ok, commit(state, [%{"kind" => "suspended"}])}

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

  def handle_info({:wanda_delta, pid, delta}, state) do
    # Only the request that is running now is passed on.
    if Enum.any?(state.tasks, &match?({_ref, {:model, _meta, %{pid: ^pid}}}, &1)),
      do: broadcast(state, {:delta, delta})

    {:noreply, state}
  end

  def handle_info({:wanda_output, pid, output}, state) do
    # Only a call that is running now is passed on.
    for {_ref, {:tool, id, %{pid: ^pid}}} <- state.tasks,
        do: broadcast(state, {:output, id, output})

    {:noreply, state}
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
    {:ok, core} = Core.open(state.config.core, turn.run_id)

    open = %{
      # What the core takes of a tool, as the operator's rules have it. The rest is for the model.
      "tools" =>
        state.config.tools
        |> Policy.apply_to(state.config.policy)
        |> Enum.map(&Map.take(&1, @tool_fields)),
      "mode" => state.projection.mode,
      # A turn that is taken up again keeps its limit, but may always answer once.
      "max_model_calls" => max(state.config.max_model_calls - turn.replies, 1),
      "hooks" => state.config.hook_points,
      "unfinished" => unfinished,
      "queued" => Enum.map(queued, &Map.take(&1, ["id", "lane", "source"])),
      "resume" => resume
    }

    # Sent only when true: an older core rejects the unknown name whole, and a
    # fresh turn needs no closing note anyway.
    open = if Projection.on_result?(state.projection), do: Map.put(open, "on_result", true), else: open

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

      # A stray or late hook answer names no call the core is waiting for. The core changed
      # nothing. The answer is re-sent as a stop in the shape the pending point takes;
      # `pending_hook` is kept (only `core` is updated) so that retry can carry the pending
      # hook's id. It is dropped only when the retry already equals the refused body
      # (`retry == body`), not because pending was cleared. With no hook pending,
      # `refused_stop` can still build a retry carrying the body's id, so the answer is
      # likewise dropped only in that `retry == body` case.
      {:ok, [%{type: "error", body: %{"reason" => "unknown_call"}}], core}
      when type == "hook.result" ->
        unknown_call_retry(%{state | core: core}, body, events)

      {:ok, effects, core} ->
        # An unknown_call may arrive with other effects: run those effects first, then
        # retry the hook answer, so no effect in the batch is dropped.
        if type == "hook.result" and
             Enum.any?(effects, &match?(%{type: "error", body: %{"reason" => "unknown_call"}}, &1)) do
          unknowns =
            Enum.count(effects, &match?(%{type: "error", body: %{"reason" => "unknown_call"}}, &1))

          if unknowns > 1 do
            Logger.warning(
              "session #{state.id}: #{unknowns - 1} further unknown_call errors in one batch were dropped"
            )
          end

          pending_before = state.pending_hook

          {state, more} =
            Enum.reduce(effects, {%{state | core: core}, []}, fn effect, {state, more} ->
              if match?(%{type: "error", body: %{"reason" => "unknown_call"}}, effect) do
                {state, more}
              else
                {state, next} = effect(effect.type, effect.body, state)
                {state, more ++ next}
              end
            end)

          # If running those effects set a new pending hook, the refused answer is
          # stale: retrying with the new pending id would stop the wrong call, so
          # it is dropped and the new hook's own task will answer. A turn.end among
          # those effects closed the core likewise.
          cond do
            is_nil(state.core) ->
              Logger.warning("session #{state.id}: a hook answer came after the turn ended and was dropped")
              drive(state, events ++ more)

            not is_nil(state.pending_hook) and state.pending_hook != pending_before ->
              Logger.warning("session #{state.id}: a stale hook answer was dropped; a new hook is pending")
              drive(state, events ++ more)

            true ->
              unknown_call_retry(state, body, events ++ more)
          end
        else
          {state, more} =
            Enum.reduce(effects, {%{state | core: core}, []}, fn effect, {state, more} ->
              {state, next} = effect(effect.type, effect.body, state)
              {state, more ++ next}
            end)

          drive(state, events ++ more)
        end

      {:error, reason} ->
        exit({:core, reason})
    end
  end

  # The pending hook is kept for the retry, so its id survives a second refusal; a retry that
  # is already the canonical stop shape would only be refused again, so it is dropped.
  defp unknown_call_retry(state, body, events), do: retry_hook_stop(state, body, events)

  # Retry in the pending point's shape; if that is the refused body itself, the pending
  # point is stale relative to the core, so retry once in the other shape (id toggled),
  # with pending cleared so a further refusal cannot loop between the two shapes. Only
  # when neither shape differs is the answer dropped (and pending cleared here, inside
  # drive, so finished/3 cannot revive a stale id).
  defp retry_hook_stop(state, body, events) do
    retry = refused_stop(state, body)
    alt = alt_stop(body, retry)

    cond do
      retry != body ->
        drive(state, [{"hook.result", retry} | events])

      alt != nil ->
        drive(%{state | pending_hook: nil}, [{"hook.result", alt} | events])

      true ->
        Logger.warning("session #{state.id}: a hook answer came too late and was dropped")
        drive(%{state | pending_hook: nil}, events)
    end
  end

  defp alt_stop(body, retry) do
    cond do
      is_binary(retry["id"]) -> %{"stop" => true}
      valid_id?(body["id"]) -> %{"id" => body["id"], "stop" => true}
      true -> nil
    end
  end

  # What a model or a hook wrote can be past the core's limits, such as arguments nested too deep.
  # The core changes nothing when it refuses, so the step is answered as failed.
  defp refused(state, "model.done", _body, reason, events) do
    Logger.warning("session #{state.id}: the core refused the model's reply: #{reason}")
    drive(%{state | reply: nil}, [{"model.error", %{}} | events])
  end

  defp refused(state, "hook.result", body, _reason, events) do
    Logger.warning("session #{state.id}: the core refused a hook answer, answering as stopped")
    retry_hook_stop(state, body, events)
  end

  # A stop answer in the shape the pending point takes. The id is the pending hook's own,
  # carried through the retry by keeping `pending_hook` set; the refused event body supplies
  # it only for a known `before_tool` point. An id is sent only where the point expects one:
  # one sent to `before_model` or `stop` (or when no hook is pending, so the point is
  # unknown) is refused as unknown, so it is never attached then.
  defp refused_stop(state, body) do
    {point, pending_id} =
      case state.pending_hook do
        {point, id, _token} -> {point, id}
        {point, id} -> {point, id}
        _other -> {nil, nil}
      end

    # Pending and body ids cross the same trust boundary: both are validated the same way,
    # wherever the pending id was recorded from.
    id =
      cond do
        point == :before_tool and valid_id?(pending_id) -> pending_id
        point == :before_tool and valid_id?(body["id"]) -> body["id"]
        true -> nil
      end

    stop = %{"stop" => true}
    if id, do: Map.put(stop, "id", id), else: stop
  end

  # The core's contract for an id (docs/PROTOCOL.md): 1..128 bytes written without a
  # backslash. The core also rejects escaped strings, so a quote, control character
  # or DEL — which JSON encoding would have to escape — is not a sendable id either.
  defp valid_id?(id),
    do:
      is_binary(id) and String.valid?(id) and byte_size(id) in 1..@max_name and
        not String.contains?(id, "\\") and not String.contains?(id, "\"") and
        not String.match?(id, ~r/[\x00-\x1F\x7F]/)

  defp effect("journal.append", %{"n" => n, "rows" => rows}, state) do
    state = commit(state, Enum.map(rows, &journalled(&1, state)))
    admitted = for %{"row" => "input", "id" => id} <- rows, into: MapSet.new(), do: id
    state = %{state | sent: MapSet.difference(state.sent, admitted)}
    {state, more} = top_up(state)
    {state, [{"journal.ack", %{"n" => n}} | more]}
  end

  defp effect("model.request", %{"nudge" => nudge}, state) do
    %{provider: {provider, opts}} = state.config
    context = Projection.context(state.projection)
    session = self()

    emit = fn delta ->
      send(session, {:wanda_delta, self(), delta})
      :ok
    end

    {start_task(state, :model, nil, fn -> provider.reply(context, nudge, emit, opts) end), []}
  end

  defp effect("tool.execute", %{"calls" => calls}, state) do
    # Durable before anything runs: after a crash these calls are never run again.
    state = commit(state, Enum.map(calls, &%{"kind" => "started", "id" => &1["id"]}))
    {Enum.reduce(calls, state, &execute/2), []}
  end

  defp effect("tool.interrupt", %{"id" => id}, state) do
    for {_ref, {:tool, ^id, task}} <- state.tasks, do: send(task.pid, {:wanda_interrupt, id})

    case Enum.find(state.tasks, &match?({_ref, {:question, ^id, _task}}, &1)) do
      nil -> {state, []}
      {ref, {:question, _id, task}} -> set_aside(state, ref, id, task)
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
    meta = {point, body["id"], make_ref()}
    state = %{state | pending_hook: meta}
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
    request = call |> request() |> Map.put(:session, state.id) |> with_context(state)
    session = self()

    emit = fn output ->
      send(session, {:wanda_output, self(), output})
      :ok
    end

    start_task(state, :tool, call["id"], fn -> executor.run(request, emit, opts) end)
  end

  # A question is a pure wait, which steering ends. An answer that came first is kept.
  defp set_aside(state, ref, id, task) do
    result =
      case Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _unanswered -> {:error, "set aside: a new message arrived before an answer"}
      end

    answered(%{state | tasks: Map.delete(state.tasks, ref)}, id, result)
  end

  # Plan mode refuses what only an approval would have let run.
  defp refuse_approvals(state) do
    reading = for %{"name" => name, "class" => "read"} <- state.config.tools, do: name

    state.tasks
    |> Enum.filter(fn
      {_ref, {:approval, id, _task}} -> called(state, id) not in reading
      _other -> false
    end)
    |> Enum.reduce(state, fn {ref, {:approval, id, task}}, state ->
      # An earlier refusal may have ended the turn, and the rest with it.
      if is_map_key(state.tasks, ref) do
        Task.shutdown(task, :brutal_kill)
        finished(:approval, id, false, %{state | tasks: Map.delete(state.tasks, ref)})
      else
        state
      end
    end)
  end

  defp called(%{projection: %{turn: %{batch: batch}}}, id),
    do: Enum.find_value(batch, &(&1["id"] == id && &1["name"]))

  defp called(_state, _id), do: nil

  # The calls of a model reply, or of a hook, as the callbacks see them.
  defp with_context(request, %{config: %{executor: {executor, opts}}} = state) do
    if Code.ensure_loaded?(executor) and function_exported?(executor, :context, 3) do
      context = executor.context(request, Projection.context(state.projection), opts)
      Map.put(request, :context, context)
    else
      request
    end
  end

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

  defp start_task(state, kind, meta, work) do
    task = Task.async(work)
    %{state | tasks: Map.put(state.tasks, task.ref, {kind, meta, task})}
  end

  defp finished(state, ref, result) do
    {{kind, meta, _task}, tasks} = Map.pop!(state.tasks, ref)
    finished(kind, meta, result, %{state | tasks: tasks})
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

  defp finished(:hook, {point, id, token}, answer, %{pending_hook: {^point, ^id, ^token}} = state) do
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

    # The core takes an answer about a call only under that call's (valid) id.
    body = if point == :before_tool and valid_id?(id), do: Map.put(body, "id", id), else: body
    sent = {point, id, token}
    state = drive(%{state | pending_hook: sent}, [{"hook.result", body}])
    # The answer is spent once the core has taken it, unless a newer hook has taken its
    # place meanwhile: a stale pending id must never shape a later point's answer.
    if state.pending_hook == sent, do: %{state | pending_hook: nil}, else: state
  end

  # A hook whose token is no longer the pending hook's finished late (for example after
  # its turn was cancelled): its answer is not the pending hook's, so it is dropped and
  # the pending hook, if any, keeps its own task's answer.
  defp finished(:hook, {_point, _id, _token}, _answer, state) do
    Logger.error(
      "session #{state.id}: a hook finished late and its answer was not applied"
    )

    state
  end

  # A hook task started by any other shape of meta answers as the point it names, with no
  # call id unless the meta is the id itself. The token is the pending hook's own when it
  # names this point and id, so the clearing check in the 3-tuple clause can match it;
  # a freshly minted token would never equal the pending hook and would leak a stale id.
  defp finished(:hook, {point, id}, answer, state),
    do: finished(:hook, {point, id, hook_token(state, point, id)}, answer, state)

  defp hook_token(%{pending_hook: {point, id, token}}, point, id), do: token
  defp hook_token(_state, _point, _id), do: make_ref()

  defp finished(:hook, id, answer, state) when is_binary(id),
    do: finished(:hook, {:before_tool, id}, answer, state)

  defp finished(:hook, point, answer, state) when is_atom(point),
    do: finished(:hook, {point, nil}, answer, state)

  # An unrecognised meta invents no point, and its answer may belong to an earlier hook
  # that finished late: applying its cont or args rewrite to the pending hook could run
  # one call with another call's rewrite. So the answer is never applied; the pending
  # hook is answered as stopped (in its own shape) to unblock the turn, or, with no hook
  # pending, the failure is logged and nothing is sent.
  defp finished(:hook, _meta, _answer, state) do
    case state.pending_hook do
      {_point, _id, _token} = sent ->
        Logger.error(
          "session #{state.id}: a hook finished with unrecognised metadata; its answer was not applied and the pending hook was answered as stopped"
        )

        state = drive(%{state | pending_hook: sent}, [{"hook.result", refused_stop(state, %{})}])
        if state.pending_hook == sent, do: %{state | pending_hook: nil}, else: state

      _other ->
        Logger.error("session #{state.id}: a hook finished with unrecognised metadata and no pending hook")
        state
    end
  end

  # Records what a call came to, and gives the event that tells the core.
  defp answered(state, id, result) do
    {ok, content} =
      case result do
        {:ok, content} -> {true, content}
        {:error, content} -> {false, content}
        _crashed -> {false, "the executor failed, and the call may have had effects"}
      end

    {ok, content} =
      if kept?(state, content),
        do: {ok, content},
        else: {false, "the content of the call could not be kept"}

    state = commit(state, [%{"kind" => "outcome", "id" => id, "ok" => ok, "content" => content}])
    {state, [{"tool.result", %{"id" => id, "ok" => ok, "content" => ""}}]}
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

  defp room_in_journal?(state, content),
    do: state.journal.size + (json_size(content) || 0) <= state.config.max_journal_bytes

  defp json_size(content) do
    byte_size(JSON.encode!(content))
  rescue
    _error -> nil
  end

  # A call that is cut here may have had effects, which the core's row says.
  defp stop_tasks(state) do
    for {_ref, {_kind, _meta, task}} <- state.tasks, do: Task.shutdown(task, :brutal_kill)
    %{state | tasks: %{}}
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
