# Origin: forge
defmodule Forge.Projection do
  @moduledoc """
  What a session's journal amounts to: the queue, the turn in progress and the model's context.

  It is a pure fold over the commits, so that the session that writes them, the recovery that reads
  them at boot and a test see the same state.
  """

  alias Forge.Journal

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
          asked: %{optional(String.t()) => :open | :refused},
          requests: non_neg_integer(),
          cuts: non_neg_integer(),
          nudges: non_neg_integer(),
          repeats: non_neg_integer(),
          previous: [map()],
          expired: boolean()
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
    _no_session -> {:error, :corrupt}
  end

  @spec apply_commit(t(), Journal.commit()) :: t()
  def apply_commit(%__MODULE__{} = state, %{at: at, entries: entries}),
    do: Enum.reduce(entries, %{state | updated_at: at}, &entry(&2, &1))

  @doc "The model's context, oldest first."
  @spec context(t()) :: [map()]
  def context(%__MODULE__{messages: messages}), do: Enum.reverse(messages)

  @doc "The calls of the open turn that are held until an approval is answered, in order."
  @spec gated(t()) :: [map()]
  def gated(%__MODULE__{turn: nil}), do: []

  def gated(%__MODULE__{turn: turn}) do
    for %{"id" => id} = call <- turn.batch, held?(turn, id), do: call
  end

  @doc "Where the guards of a turn stand, as the core takes them when the turn is taken up again."
  @spec counted(turn()) :: map()
  def counted(turn) do
    %{
      # A journal from before requests were recorded still has the replies.
      "model_calls" => max(turn.requests, turn.replies),
      "cuts" => turn.cuts,
      "nudges" => turn.nudges,
      "repeats" => turn.repeats,
      "previous" => turn.previous,
      "on_result" => turn.last == :result
    }
  end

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

      cond do
        is_map_key(turn.outcomes, id) ->
          {ok, _content} = turn.outcomes[id]
          Map.put(call, "ok", ok)

        held?(turn, id) ->
          Map.put(call, "args", Enum.find(turn.batch, &(&1["id"] == id))["args"])

        turn.asked[id] == :refused ->
          Map.put(call, "refused", true)

        true ->
          call
      end
    end
  end

  defp held?(turn, id) do
    turn.asked[id] == :open and not MapSet.member?(turn.started, id) and
      not is_map_key(turn.results, id)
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
      asked: %{},
      requests: 0,
      cuts: 0,
      nudges: 0,
      repeats: 0,
      previous: [],
      expired: false
    }

    %{state | turn: turn, turns: state.turns + 1}
  end

  # The content of an admitted input is what was accepted under its id.
  defp entry(state, %{"kind" => "input", "id" => id} = row) do
    accepted = Enum.find(state.queue, %{}, &(&1["id"] == id))

    message =
      row
      |> Map.take(["id", "lane", "source"])
      |> Map.merge(%{"role" => "user", "content" => accepted["content"]})

    turn = %{state.turn | last: :input}
    # The operator has spoken: a batch that they ask for again is not a loop.
    turn = if row["source"] == "operator", do: forget_batches(turn), else: turn

    %{state | queue: without(state.queue, id), messages: [message | state.messages], turn: turn}
  end

  defp entry(state, %{"kind" => "assistant", "calls" => calls} = row) do
    message = %{"role" => "assistant", "text" => row["text"], "calls" => calls}

    turn = %{
      state.turn
      | last: :assistant,
        replies: state.turn.replies + 1,
        batch: calls,
        stop: row["stop"],
        results: %{},
        started: MapSet.new(),
        outcomes: %{},
        asked: %{},
        nudges: 0
    }

    %{state | messages: [message | state.messages], turn: guarded(turn, calls, row["stop"])}
  end

  # A request is counted when it is made, whether or not a reply ever comes.
  defp entry(state, %{"kind" => "model_request"}),
    do: %{state | turn: %{state.turn | requests: state.turn.requests + 1}}

  # A reply with neither text nor calls has no row of its own.
  defp entry(state, %{"kind" => "empty_reply"}),
    do: %{state | turn: %{state.turn | nudges: state.turn.nudges + 1}}

  defp entry(state, %{"kind" => "approval_requested", "id" => id}),
    do: %{state | turn: %{state.turn | asked: Map.put(state.turn.asked, id, :open)}}

  # An approval is not kept: only a refusal changes what the next process does.
  defp entry(state, %{"kind" => "approval_answered", "approved" => true}), do: state

  defp entry(state, %{"kind" => "approval_answered", "id" => id}),
    do: %{state | turn: %{state.turn | asked: Map.put(state.turn.asked, id, :refused)}}

  defp entry(state, %{"kind" => "expired"}),
    do: %{state | turn: %{state.turn | expired: true}}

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
  # So does one in which something ran out of time.
  defp entry(state, %{"kind" => "turn_ended", "reason" => reason}) do
    held = reason != "text_response" or match?(%{expired: true}, state.turn)
    %{state | turn: nil, last_end: reason, held: held}
  end

  # A process records `busy` before it works and `rest` when it is done. Each `busy` that is never
  # matched is a failure, until a stable run forgets them.
  defp entry(state, %{"kind" => "busy"}), do: %{state | failures: state.failures + 1}

  defp entry(state, %{"kind" => "rest"}), do: %{state | failures: max(state.failures - 1, 0)}

  defp entry(state, %{"kind" => "stable"}), do: %{state | failures: 0}
  defp entry(state, %{"kind" => "gave_up"}), do: %{state | gave_up: true}
  defp entry(state, %{"kind" => "revived"}), do: %{state | gave_up: false, failures: 0}

  # What was refused in one mode may be asked for again in the other.
  defp entry(state, %{"kind" => "mode", "mode" => mode}) when mode in ["work", "plan"] do
    turn = if state.turn && mode != state.mode, do: forget_batches(state.turn), else: state.turn

    %{state | mode: mode, turn: turn}
  end

  defp entry(state, %{"kind" => "suspended"}), do: %{state | suspended: true}
  defp entry(state, %{"kind" => "resumed"}), do: %{state | suspended: false}

  # The counts of the core's guards, kept as it keeps them.
  defp guarded(turn, [], "length"), do: turn
  defp guarded(turn, [], _stop), do: forget_batches(%{turn | cuts: 0})

  defp guarded(turn, _calls, "length"), do: forget_batches(%{turn | cuts: turn.cuts + 1})

  defp guarded(turn, calls, _stop) do
    batch = Enum.map(calls, &Map.take(&1, ["name", "args"]))

    if batch === turn.previous,
      do: %{turn | cuts: 0, repeats: turn.repeats + 1},
      else: %{turn | cuts: 0, previous: batch, repeats: 0}
  end

  defp forget_batches(turn), do: %{turn | previous: [], repeats: 0}

  defp without(queue, id), do: Enum.reject(queue, &(&1["id"] == id))
end
