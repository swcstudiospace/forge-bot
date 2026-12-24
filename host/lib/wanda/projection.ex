# Origin: wanda
defmodule Wanda.Projection do
  @moduledoc """
  What a session's journal amounts to: the queue, the turn in progress and the model's context.

  It is a pure fold over the commits, so that the session that writes them, the recovery that reads
  them at boot and a test see the same state.
  """

  alias Wanda.Journal

  require Logger

  # The kinds of entry that this version reads.
  @kinds ~w(accepted turn_started input assistant started outcome result note turn_ended busy rest
            stable gave_up revived mode suspended resumed)

  defstruct queue: [],
            turn: nil,
            turns: 0,
            messages: [],
            held: false,
            mode: "work",
            suspended: false,
            gave_up: false,
            failures: 0,
            last_end: nil,
            last_turn_inputs: [],
            updated_at: 0

  @typedoc "An input that was accepted and not yet admitted to a turn."
  @type input :: %{required(String.t()) => term()}

  @type turn :: %{
          run_id: String.t(),
          last: nil | :input | :assistant | :result | {:note, String.t()},
          replies: non_neg_integer(),
          batch: [map()],
          stop: String.t() | nil,
          results: %{optional(String.t()) => String.t()},
          started: MapSet.t(String.t()),
          outcomes: %{optional(String.t()) => {boolean(), term()}},
          inputs: [map()],
          calls: %{optional(String.t()) => String.t()}
        }

  @type t :: %__MODULE__{
          queue: [input()],
          turn: turn() | nil,
          turns: non_neg_integer(),
          messages: [map()],
          held: boolean(),
          mode: String.t(),
          suspended: boolean(),
          gave_up: boolean(),
          failures: non_neg_integer(),
          last_end: String.t() | nil,
          last_turn_inputs: [map()],
          updated_at: integer()
        }

  @typedoc "What a session with no core running has to do next."
  @type step ::
          :idle
          | {:close, String.t()}
          | {:open, resume :: boolean(), unfinished :: [map()]}

  @spec build([Journal.commit()]) :: t()
  def build(commits), do: Enum.reduce(commits, %__MODULE__{}, &apply_commit(&2, &1))

  @doc "As `build/1`, for a journal from disk, which may hold what no session writes."
  @spec load([Journal.commit()]) :: {:ok, t()} | {:error, :corrupt}
  def load(commits) do
    {:ok, build(commits)}
  rescue
    # Only a wrong-shaped journal entry is :corrupt. Other errors are programming
    # errors in build/1 itself: re-raise them instead of masking them as corruption.
    # Only the kind of the error and the top stack frame (module.function/arity, no args)
    # are logged: messages/values can hold what the session holds. The {:error,:corrupt}
    # return is what Session.init stops on and the warden marks the session down for.
    error in [
      FunctionClauseError,
      KeyError,
      BadMapError,
      Protocol.UndefinedError,
      ArgumentError,
      CaseClauseError,
      MatchError,
      ArithmeticError,
      BadArgumentError,
      UndefinedFunctionError,
      IndexError
    ] ->
      kind =
        case error do
          %_{__struct__: struct} -> inspect(struct)
          _other -> "non-exception"
        end

      where =
        case __STACKTRACE__ do
          [{mod, fun, arity, _loc} | _] when is_integer(arity) -> " at #{inspect(mod)}.#{fun}/#{arity}"
          [{mod, fun, _args, _loc} | _] -> " at #{inspect(mod)}.#{fun}"
          _none -> ""
        end

      Logger.error("a journal does not add up to a session: #{kind}#{where}")
      {:error, :corrupt}
    # No catch: a throw/exit from build/1 is a programming error, re-raised as such
    # rather than masked as :corrupt.
  end

  @spec apply_commit(t(), Journal.commit()) :: t()
  def apply_commit(%__MODULE__{} = state, %{at: at, entries: entries}),
    do: Enum.reduce(entries, %{state | updated_at: at}, &entry(&2, &1))

  @doc "Whether the turn's last row is a result, which a turn may not end on."
  @spec on_result?(t()) :: boolean()
  def on_result?(%__MODULE__{turn: %{last: :result}}), do: true
  def on_result?(%__MODULE__{}), do: false

  @doc "The model's context, oldest first."
  @spec context(t()) :: [map()]
  def context(%__MODULE__{messages: messages}), do: Enum.reverse(messages)

  @doc "Whether the journal holds work that a session would take up now."
  @spec pending?(t()) :: boolean()
  def pending?(%__MODULE__{gave_up: true}), do: false
  def pending?(%__MODULE__{turn: nil} = state), do: startable?(state)
  def pending?(%__MODULE__{}), do: true

  @doc """
  What to do next, from the last row that the turn journalled. `ends_turn` names the tools that
  end a turn once they have succeeded.
  """
  @spec next(t(), MapSet.t(String.t())) :: step()
  def next(%__MODULE__{turn: nil} = state, _ends_turn),
    do: if(startable?(state), do: {:open, false, []}, else: :idle)

  def next(%__MODULE__{turn: turn}, ends_turn) do
    case turn.last do
      nil ->
        {:open, false, []}

      :input ->
        {:open, true, []}

      {:note, reason} ->
        {:close, reason}

      :assistant when turn.batch == [] ->
        {:close, if(turn.stop == "length", do: "output_limit", else: "text_response")}

      :assistant ->
        {:open, true, unfinished(turn)}

      :result ->
        case unfinished(turn) do
          [] ->
            if ended_by_tool?(turn, ends_turn),
              do: {:close, "text_response"},
              else: {:open, true, []}

          calls ->
            {:open, true, calls}
        end
    end
  end

  defp startable?(%__MODULE__{queue: queue, held: held, suspended: suspended}),
    do: queue != [] and not held and not suspended

  # The calls of the last reply that have no result row, in the order the model asked.
  defp unfinished(turn) do
    for %{"id" => id, "name" => name} <- turn.batch, not is_map_key(turn.results, id) do
      call = %{"id" => id, "name" => name, "started" => MapSet.member?(turn.started, id)}

      case turn.outcomes do
        %{^id => {ok, _content}} -> Map.put(call, "ok", ok)
        _none -> call
      end
    end
  end

  defp ended_by_tool?(turn, ends_turn) do
    Enum.any?(turn.batch, fn %{"id" => id, "name" => name} ->
      turn.results[id] == "ok" and MapSet.member?(ends_turn, name)
    end)
  end

  # A later input with a queued id takes its place at the back, as in the core.
  defp entry(state, %{"kind" => "accepted"} = accepted) do
    input = Map.take(accepted, ["id", "lane", "source", "content"])
    %{state | queue: without(state.queue, input["id"]) ++ [input], held: false}
  end

  defp entry(state, %{"kind" => "turn_started", "run_id" => run_id}) do
    turn = %{
      run_id: run_id,
      last: nil,
      replies: 0,
      batch: [],
      stop: nil,
      results: %{},
      started: MapSet.new(),
      outcomes: %{},
      inputs: [],
      calls: %{}
    }

    %{state | turn: turn, turns: state.turns + 1, last_turn_inputs: []}
  end

  # The content of an admitted input is what was accepted under its id.
  defp entry(state, %{"kind" => "input", "id" => id} = row) do
    accepted = Enum.find(state.queue, %{}, &(&1["id"] == id))

    message =
      row
      |> Map.take(["id", "lane", "source"])
      |> Map.merge(Map.take(accepted, ["lane", "source"]))
      |> Map.merge(%{"role" => "user", "content" => accepted["content"]})

    %{
      state
      | queue: without(state.queue, id),
        messages: [message | state.messages],
        turn: %{state.turn | last: :input, inputs: [message | Map.get(state.turn, :inputs, [])]}
    }
  end

  defp entry(state, %{"kind" => "assistant", "calls" => calls} = row) do
    message = %{"role" => "assistant", "text" => row["text"], "calls" => calls}

    # Every batch of the turn is kept by id, not only the last: a hook/approval
    # or a still-running call of an earlier batch must still be classified.
    prior = Map.get(state.turn, :calls, %{})

    seen =
      if is_list(calls) do
        Enum.reduce(calls, prior, fn
          %{"id" => id, "name" => name}, acc when is_binary(id) -> Map.put(acc, id, name)
          _call, acc -> acc
        end)
      else
        prior
      end

    turn = %{
      state.turn
      | last: :assistant,
        replies: state.turn.replies + 1,
        batch: calls,
        calls: seen,
        stop: row["stop"],
        results: %{},
        started: MapSet.new(),
        outcomes: %{}
    }

    %{state | messages: [message | state.messages], turn: turn}
  end

  defp entry(state, %{"kind" => "started", "id" => id}),
    do: %{state | turn: %{state.turn | started: MapSet.put(state.turn.started, id)}}

  defp entry(state, %{"kind" => "outcome", "id" => id, "ok" => ok, "content" => content}) do
    outcomes = Map.put(state.turn.outcomes, id, {ok, content})
    %{state | turn: %{state.turn | outcomes: outcomes}}
  end

  defp entry(state, %{"kind" => "result", "id" => id, "status" => status} = row) do
    content =
      case state.turn.outcomes do
        %{^id => {_ok, content}} -> content
        _none -> nil
      end

    message =
      row
      |> Map.take(["id", "name", "status", "why"])
      |> Map.merge(%{"role" => "tool", "content" => content})

    turn = %{state.turn | last: :result, results: Map.put(state.turn.results, id, status)}
    %{state | messages: [message | state.messages], turn: turn}
  end

  defp entry(state, %{"kind" => "note", "reason" => reason}),
    do: %{state | turn: %{state.turn | last: {:note, reason}}}

  # A turn that did not finish leaves the queue waiting for the next input, so that a failing
  # request is not made again and again.
  defp entry(state, %{"kind" => "turn_ended", "reason" => reason}) do
    # Keep the ended turn's admitted inputs until the next turn starts, so a
    # retry after `interrupted` (turn nil, nothing queued) is still a duplicate.
    last = if state.turn, do: Map.get(state.turn, :inputs, []), else: state.last_turn_inputs
    %{state | turn: nil, last_end: reason, held: reason != "text_response", last_turn_inputs: last}
  end

  # A process records `busy` before it works and `rest` when it is done. Each `busy` that is never
  # matched is a failure, until a stable run forgets them.
  defp entry(state, %{"kind" => "busy"}), do: %{state | failures: state.failures + 1}

  defp entry(state, %{"kind" => "rest"}), do: %{state | failures: max(state.failures - 1, 0)}

  defp entry(state, %{"kind" => "stable"}), do: %{state | failures: 0}
  defp entry(state, %{"kind" => "gave_up"}), do: %{state | gave_up: true}
  defp entry(state, %{"kind" => "revived"}), do: %{state | gave_up: false, failures: 0}

  defp entry(state, %{"kind" => "mode", "mode" => mode}) when mode in ["work", "plan"],
    do: %{state | mode: mode}

  defp entry(state, %{"kind" => "suspended"}), do: %{state | suspended: true}
  defp entry(state, %{"kind" => "resumed"}), do: %{state | suspended: false}

  # A kind that this version does not know, such as one a newer host wrote before it was rolled
  # back, changes nothing. A known kind in a wrong shape still fails, which `load/1` reports.
  defp entry(state, %{"kind" => kind}) when is_binary(kind) and kind not in @kinds do
    Logger.warning("ignoring a journal entry of unknown kind #{inspect(kind)}")
    state
  end

  defp without(queue, id), do: Enum.reject(queue, &(&1["id"] == id))
end
