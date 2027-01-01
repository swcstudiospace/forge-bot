# Origin: wanda
defmodule Wanda.Session do
  @moduledoc """
  One session: its journal, the core that runs its turn and the work that the core asks for.

  Every state change that matters is durable before anything acts on it. An input is journalled
  before it is acknowledged, the rows of a reply before the core is told that it has them, and the
  start of a call before the call runs. So a session that dies at any point is taken up again from
  its journal by the next process, which loses no input and runs no tool call twice. It goes on with
  the counts of the turn's guards, and asks again for an approval that was open. Hooks are not
  journalled before they run: after a crash they run again, so a hook's side effect can happen
  twice.

  Every task that the core asks for has a time limit (`timeouts`, see `Wanda.Host`). One that runs
  out is killed and counts as failed.

  What the session tells the model of itself, the system prompt and the tool definitions, is
  journalled once and every request is built from that entry; a later change is told in a notice.
  With a `window`, the core plans before each request what of the context to drop, trim or
  summarise so that it fits (`Wanda.Compaction`), and the journal keeps all of it.

  A session that dies is restarted by its `Wanda.Warden`.
  """

  use GenServer, restart: :temporary

  alias Wanda.{Clarify, Compaction, Core, History, Journal, Lease, Policy, Projection}
  alias Wanda.Host.Config

  require Logger

  @tool_fields ~w(name class decision interruptible ends_turn required)
  @clarify "clarify"
  @history_search "history_search"
  # The core holds at most this many inputs. The rest wait here.
  @core_queue 256
  @max_calls 128
  @max_args 524_288
  # The most that the arguments in an `open` may take, which leaves room in its frame for the rest.
  @max_open_args 786_432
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
    # The model request in hand: its nudge, and whether it was made again after an overflow.
    :asking,
    working: false,
    tasks: %{},
    sent: MapSet.new()
  ]

  @doc false
  def start_link({%Config{} = config, id, warden}),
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
          _ = commit(state, [%{"kind" => "gave_up"}])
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
  def handle_call({:input, %{"content" => content} = input, size}, from, state) do
    cond do
      # A retry of an input that a turn already took: the model must not see it twice.
      MapSet.member?(state.projection.admitted, input["id"]) ->
        {:reply, :ok, state}

      state.journal.size + size > state.config.max_journal_bytes ->
        {:reply, {:error, :journal_full}, state}

      true ->
        accept(%{input | "content" => plain(content)}, from, state)
    end
  end

  # Deltas and output are calls, so that a chatty task waits for the session instead of filling its
  # mailbox. Only what runs now is passed on.
  def handle_call({:delta, delta}, {pid, _tag}, state) do
    if Enum.any?(state.tasks, &match?({_ref, {:model, _meta, %{pid: ^pid}}}, &1)),
      do: broadcast(state, {:delta, delta})

    {:reply, :ok, state}
  end

  def handle_call({:output, output}, {pid, _tag}, state) do
    for {_ref, {:tool, id, %{pid: ^pid}}} <- state.tasks,
        do: broadcast(state, {:output, id, output})

    {:reply, :ok, state}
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
    {kind, meta, task} = Map.fetch!(state.tasks, ref)

    # An answer that came in as the time ran out is kept.
    result =
      case Task.shutdown(task, :brutal_kill) do
        {:ok, answer} ->
          answer

        # It had crashed by then, which is said as a crash, not as running out of time.
        {:exit, _reason} ->
          :crashed

        nil ->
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

  defp send_open(state, core, turn, queued, resume, unfinished) do
    counted = Projection.counted(turn)

    # The calls that wait for an approval take their arguments along, and the last batch goes with
    # them only if both fit.
    held = Enum.filter(unfinished, &is_map_key(&1, "args"))

    {counted, previous} =
      if args_bytes(held ++ turn.previous) > @max_open_args,
        do: {%{counted | "repeats" => 0}, []},
        else: {counted, turn.previous}

    open = %{
      # What the core takes of a tool, as the operator's rules have it. The rest is for the model.
      "tools" =>
        state.config.tools
        |> Policy.apply_to(state.config.policy)
        |> Enum.map(&Map.take(&1, @tool_fields)),
      "mode" => state.projection.mode,
      "max_model_calls" => state.config.max_model_calls,
      # A turn that is taken up again goes on from the counts that the journal holds.
      "counted" => counted,
      "previous" => previous,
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

  defp ensure_turn(%{projection: %{turn: nil, turns: turns}} = state) do
    started = %{"kind" => "turn_started", "run_id" => "#{state.id}.#{turns + 1}"}
    commit(state, [started | announcement(state)])
  end

  defp ensure_turn(state), do: state

  # The prefix where the journal has none, or a notice of what has changed since the model was
  # last told.
  defp announcement(%{projection: projection, config: %{definitions: definitions}}) do
    case projection.announced || projection.prefix do
      nil ->
        [Map.put(definitions, "kind", "prefix")]

      ^definitions ->
        []

      told ->
        case notice(told, definitions) do
          nil -> []
          text -> [Map.merge(definitions, %{"kind" => "notice", "content" => text})]
        end
    end
  end

  # Nil where only the order of the tools differs.
  defp notice(told, now) do
    before = Map.new(told["tools"], &{&1["name"], &1})
    changed = Enum.reject(now["tools"], &(before[&1["name"]] == &1))
    removed = Map.keys(before) -- Enum.map(now["tools"], & &1["name"])

    instructions =
      cond do
        told["system"] == now["system"] -> nil
        now["system"] == "" -> "The earlier instructions no longer apply."
        true -> "New instructions, in place of the earlier ones:\n" <> now["system"]
      end

    tools =
      if changed != [],
        do: "Tools added or changed:\n" <> Enum.map_join(changed, "\n", &JSON.encode!/1)

    gone = if removed != [], do: "Tools removed: " <> Enum.join(Enum.sort(removed), ", ")

    case Enum.reject([instructions, tools, gone], &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, "\n\n")
    end
  end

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
  defp refused(state, "model.done", _reply, reason, events) do
    Logger.warning("session #{state.id}: the core refused the model's reply: #{reason}")
    drive(%{state | reply: nil}, [{"model.error", %{}} | events])
  end

  defp refused(state, "hook.result", body, reason, events) do
    Logger.warning("session #{state.id}: the core refused a hook's answer: #{reason}")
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
    # Durable before it is made, so that a request counts even if this process dies with it.
    state = commit(state, [%{"kind" => "model_request"}])
    {ask(%{state | asking: %{nudge: nudge, retried: false}}), []}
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
    # Durable before it is asked, so that a session that dies asks again.
    state = commit(state, [%{"kind" => "approval_requested", "id" => call["id"]}])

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

  # Within a window the context is compacted first. A plan that changes something asks the model
  # itself, once what it changes is journalled.
  defp ask(%{config: %{window: nil}} = state), do: request_reply(state)

  defp ask(state) do
    case compact(state, false) do
      {:changed, state} -> state
      {:unchanged, state} -> request_reply(state)
    end
  end

  defp request_reply(%{asking: %{nudge: nudge}} = state) do
    %{provider: {provider, opts}} = state.config
    context = Projection.context(state.projection)
    session = self()

    emit = fn delta -> GenServer.call(session, {:delta, delta}, :infinity) end

    start_task(state, :model, nil, fn -> provider.reply(context, nudge, emit, opts) end)
  end

  # Asks the core what to change so that the context fits the window, and does it. The core sees
  # only the kinds and sizes of the messages.
  defp compact(state, overflow) do
    {system, messages} = split_system(Projection.context(state.projection))

    body = %{
      "window" => state.config.window,
      "prefix" => if(system, do: Compaction.tokens(system), else: 0),
      "overflow" => overflow,
      "messages" => Compaction.shape(messages)
    }

    case Core.step(state.core, "compact.plan", body) do
      {:ok, [%{type: "compact.planned", body: plan}], core} ->
        planned(%{state | core: core}, messages, plan)

      {:ok, answer, core} ->
        Logger.warning("session #{state.id}: no compaction plan: #{inspect(answer)}")
        {:unchanged, %{state | core: core}}

      {:error, reason} ->
        exit({:core, reason})
    end
  end

  defp planned(state, messages, %{"drop" => drop, "trim" => trim, "cut" => cut} = plan) do
    {drop, trim} = Compaction.shrinking(messages, drop, trim)
    {shrunk, state} = drop_and_trim(state, drop, trim)
    # What was dropped and trimmed is outside the cut, whose indices still hold.
    {_system, messages} = split_system(Projection.context(state.projection))
    budget = plan["budget"]

    case cut do
      [from, to] ->
        if Compaction.cut_shrinks?(messages, from, to, budget) do
          {:changed, summarise(state, messages, from, to, budget * 4)}
        else
          # A cut that keeps as much as it takes out would only grow the context. The core left
          # the range's own drops and trims to it, so those are made instead.
          {drop, trim} = Compaction.uncut(messages, from, to)
          {also, state} = drop_and_trim(state, drop, trim)
          asked(state, shrunk or also)
        end

      [] ->
        asked(state, shrunk)
    end
  end

  defp drop_and_trim(state, [], []), do: {false, state}

  defp drop_and_trim(state, drop, trim),
    do: {true, commit(state, [%{"kind" => "compacted", "drop" => drop, "trim" => trim}])}

  defp asked(state, true), do: {:changed, request_reply(state)}
  defp asked(state, false), do: {:unchanged, state}

  # Replaces the messages from `from` up to `to` with a summary, of the provider where it can make
  # one. Nothing of it is journalled before the summary is there.
  defp summarise(state, messages, from, to, max_bytes) do
    range = Enum.slice(messages, from, to - from)
    cut = %{cut: [from, to], range: range, max_bytes: max_bytes}
    %{provider: {provider, opts}} = state.config

    if Code.ensure_loaded?(provider) and function_exported?(provider, :summarise, 3),
      do: start_task(state, :model, cut, fn -> provider.summarise(range, max_bytes, opts) end),
      else: summarised(state, cut, :none)
  end

  # Journals the summary of a cut, or the note that stands for one, and asks the model.
  defp summarised(state, %{cut: cut, range: range, max_bytes: max_bytes}, result) do
    {summary, by} =
      case summary_of(state, result) do
        nil -> {Compaction.fallback(range, max_bytes), "fallback"}
        text -> {Compaction.bound(text, max_bytes), "model"}
      end

    entry = %{"kind" => "compacted", "cut" => cut, "summary" => summary, "by" => by}
    state |> commit([entry]) |> request_reply()
  end

  # The provider's summary, or nil where it gave none that can be kept.
  defp summary_of(_state, :none), do: nil

  defp summary_of(state, result) do
    case result do
      {:ok, text} when is_binary(text) and text != "" ->
        if String.valid?(text), do: text

      {:error, message} ->
        Logger.warning("session #{state.id}: no summary from the model: #{inspect(message)}")
        nil

      _crash_or_other ->
        Logger.warning("session #{state.id}: the provider gave no summary")
        nil
    end
  end

  # The system row, or nil, and the messages behind it.
  defp split_system([%{"role" => "system"} = system | messages]), do: {system, messages}
  defp split_system(messages), do: {nil, messages}

  # `clarify` is the host's own tool: the operator answers it, and the executor never sees it.
  defp execute(%{"name" => @clarify} = call, %{id: session, config: config} = state),
    do:
      start_task(state, :question, call["id"], fn ->
        Clarify.run(request(call), session, config.questioner)
      end)

  # `history_search` is the host's own too: it reads the session's journal.
  defp execute(%{"name" => @history_search, "args" => args} = call, state) do
    dir = Path.join(state.config.root, state.id)
    start_task(state, :tool, call["id"], fn -> History.run(args, dir) end)
  end

  defp execute(call, %{id: id, config: %{executor: {executor, opts}}} = state) do
    request = call |> request() |> Map.put(:session, id)
    session = self()
    emit = fn output -> GenServer.call(session, {:output, output}, :infinity) end

    # What an executor makes of the context runs in the task, where it can be slow or fail.
    messages =
      if Code.ensure_loaded?(executor) and function_exported?(executor, :context, 3),
        do: Projection.context(state.projection)

    start_task(state, :tool, call["id"], fn ->
      case with_context(executor, request, messages, opts) do
        {:ok, request} -> executor.run(request, emit, opts)
        :error -> {:error, "the context of the call could not be built, so it did not run"}
      end
    end)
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
    state.tasks
    |> Enum.filter(fn
      {_ref, {:approval, id, _task}} -> not reading?(state, id)
      _other -> false
    end)
    |> Enum.reduce(state, fn {ref, {:approval, id, task}}, state ->
      # An earlier refusal may have ended the turn, and the rest with it.
      if is_map_key(state.tasks, ref) do
        # An answer that may have come is dropped: plan mode refuses the call whatever it said.
        _ = Task.shutdown(task, :brutal_kill)
        finished(:approval, id, false, %{state | tasks: Map.delete(state.tasks, ref)})
      else
        state
      end
    end)
  end

  defp called(%{projection: %{turn: %{batch: batch}}}, id),
    do: Enum.find_value(batch, &(&1["id"] == id && &1["name"]))

  defp called(_state, _id), do: nil

  defp reading?(state, id) do
    name = called(state, id)
    Enum.any?(state.config.tools, &match?(%{"name" => ^name, "class" => "read"}, &1))
  end

  # The calls of a model reply, or of a hook, as the callbacks see them.
  defp request(%{"id" => id, "name" => name, "args" => args}),
    do: %{id: id, name: name, args: args}

  # A `context/3` only reads, so a call that it fails has had no effects.
  defp with_context(_executor, request, nil, _opts), do: {:ok, request}

  defp with_context(executor, request, messages, opts) do
    {:ok, Map.put(request, :context, executor.context(request, messages, opts))}
  catch
    kind, reason ->
      # Only the kind of the error is logged: its message can hold what the session holds.
      cause =
        if kind == :error,
          do: inspect(Exception.normalize(:error, reason, __STACKTRACE__).__struct__),
          else: Atom.to_string(kind)

      Logger.warning("session #{request.session}: the context of a call failed: #{cause}")
      :error
  end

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

    time_limit(task, Map.fetch!(state.config.timeouts, kind))
    %{state | tasks: Map.put(state.tasks, task.ref, {kind, meta, task})}
  end

  defp time_limit(_task, :infinity), do: :ok

  # A timer that outlives its task finds no task and is ignored.
  defp time_limit(task, within) do
    _timer = Process.send_after(self(), {:task_timeout, task.ref}, within)
    :ok
  end

  defp late(_state, :model, _meta), do: "the provider did not answer in time"

  defp late(state, :tool, id) do
    if reading?(state, id),
      do: "the call did not finish in time",
      else: "the call did not finish in time, and may have had effects"
  end

  defp late(_state, _approval_or_hook, _meta), do: "no answer came in time"

  defp finished(state, ref, result) do
    {{kind, meta, _task}, tasks} = Map.pop!(state.tasks, ref)
    finished(kind, meta, result, %{state | tasks: tasks})
  end

  # The summary of a cut, which has what it replaces as its `meta`.
  defp finished(:model, %{} = cut, result, state), do: summarised(state, cut, result)

  # The request is made once more, smaller, if anything can be made smaller.
  defp finished(
         :model,
         _meta,
         {:error, :context_overflow},
         %{config: %{window: window}, asking: %{retried: false} = asking} = state
       )
       when window != nil do
    case compact(%{state | asking: %{asking | retried: true}}, true) do
      {:changed, state} -> state
      {:unchanged, state} -> model_failed(state, :context_overflow)
    end
  end

  defp finished(:model, _meta, {:ok, reply}, state) do
    case model_done(reply, state) do
      {:ok, body} ->
        state = %{state | reply: %{"text" => text_of(reply), "stop" => body["stop"]}}

        state =
          if match?(%{"calls" => [], "text" => ""}, body) and body["stop"] != "length",
            do: commit(state, [%{"kind" => "empty_reply"}]),
            else: state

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
  defp finished(:approval, id, answer, state) do
    approved = answer == true

    state =
      commit(state, [%{"kind" => "approval_answered", "id" => id, "approved" => approved}])

    drive(state, [{"approval.answer", %{"id" => id, "approved" => approved}}])
  end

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
    {state, ok} = record(state, id, result)
    {state, [{"tool.result", %{"id" => id, "ok" => ok, "content" => ""}}]}
  end

  defp record(state, id, result) do
    {ok, content} =
      case result do
        {:ok, content} -> {true, content}
        {:error, content} -> {false, content}
        _crashed -> {false, failed(state, id)}
      end

    {ok, content} =
      case kept(state, content) do
        {:ok, content} -> {ok, content}
        :error -> {false, "the content of the call could not be kept"}
      end

    {commit(state, [%{"kind" => "outcome", "id" => id, "ok" => ok, "content" => content}]), ok}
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

  # As the journal gives it back, so that a live session reads what a restarted one would.
  defp plain(content) when is_binary(content), do: content
  defp plain(content), do: content |> JSON.encode!() |> JSON.decode!()

  # What the journal keeps of a content, if it takes it: it has a JSON form, of a bounded size,
  # and the session has room.
  defp kept(state, content) do
    json = JSON.encode!(content)
    size = byte_size(json)

    if size <= @max_kept and state.journal.size + size <= state.config.max_journal_bytes,
      do: {:ok, if(is_binary(content), do: content, else: JSON.decode!(json))},
      else: :error
  rescue
    _no_json_form -> :error
  end

  # A call that is cut here may have had effects, which the core's row says. One that had already
  # answered keeps what it answered, such as the name of the job that it started.
  defp stop_tasks(state) do
    Enum.reduce(state.tasks, %{state | tasks: %{}}, fn {_ref, {kind, meta, task}}, state ->
      case Task.shutdown(task, :brutal_kill) do
        {:ok, result} when kind in [:tool, :question] -> elem(record(state, meta, result), 0)
        _unanswered -> state
      end
    end)
  end

  # What the core takes of a reply. It gives each call an id of its own, so that no model can name
  # two calls alike, and refuses what the core would not read.
  defp model_done(%{stop: stop} = reply, state) do
    asked = Map.get(reply, :calls, [])

    with true <- is_list(asked) and Enum.all?(asked, &match?(%{name: _, args: _}, &1)),
         true <- is_binary(text_of(reply)),
         calls = identified(asked, state.projection.turn),
         true <- length(calls) <= @max_calls and args_bytes(calls) <= @max_args,
         {:ok, _text} <- kept(state, text_of(reply)) do
      {:ok, done_body(stop, text_of(reply), calls)}
    else
      _refused -> {:error, "a reply that the turn cannot take"}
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
