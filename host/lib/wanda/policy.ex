# Origin: wanda
defmodule Wanda.Policy do
  @moduledoc """
  The operator's rules (SPEC section 7): a decision, `allow`, `ask` or `deny`, for each tool that
  they name, in place of the one that the tool declares.

  The core holds its own lines whatever the rules say: plan mode runs only what reads, and an
  external action is never run without asking.

  The rules are read as each turn opens, so a change holds from the next turn. When they cannot be
  read, every tool is denied for that turn.
  """

  require Logger

  @type rules :: %{optional(String.t()) => String.t()}

  @callback rules(opts :: term()) :: {:ok, rules()} | {:error, term()}

  @decisions ~w(allow ask deny)
  # Less than a caller of the session waits, since the session waits here.
  @read_ms 2_000

  @doc "Reads the rules of a source, `nil` for none. A source that fails gives an error."
  @spec read(nil | {module(), term()}) :: {:ok, rules()} | {:error, term()}
  def read(nil), do: {:ok, %{}}

  def read({module, opts}) do
    task = Task.async(fn -> guarded(module, opts) end)

    case Task.yield(task, @read_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      _no_answer -> {:error, :no_answer}
    end
  end

  @doc "The declarations of `tools` as the rules of `source` have them."
  @spec apply_to([map()], nil | {module(), term()}) :: [map()]
  def apply_to(tools, source) do
    case read(source) do
      {:ok, rules} ->
        # A rule that names no tool is most likely a slip, and the tool it meant keeps its own.
        unknown =
          for name <- Map.keys(rules) -- Enum.map(tools, & &1["name"]),
              do: {:warning, "the policy names #{inspect(name)}, which is no tool here"}

        report(source, unknown)

        Enum.map(tools, &ruled(&1, Map.fetch(rules, &1["name"])))

      {:error, reason} ->
        message = "the policy cannot be read, so every tool is denied: #{inspect(reason)}"
        report(source, [{:error, message}])
        Enum.map(tools, &Map.put(&1, "decision", "deny"))
    end
  end

  # The rules are read at every turn, from many processes, so what was already said is kept
  # node-wide in `:persistent_term`, not per-process: a staying problem is said once, and
  # again only if it goes and comes back. The kept map is bounded; past the bound it is
  # reset, which may say a staying problem once more.
  @reported_max 64

  defp report(source, problems) do
    lock = {__MODULE__, :report}

    # Serialize the read-modify-write: without it concurrent turns both log the same problem.
    # The lock is only for the bookkeeping: it is let go before any logging,
    # so IO under it cannot stall other reporters, and if it is not got the
    # dedup is still recorded (best effort) so the next turn is not a storm.
    locked =
      try do
        :global.set_lock(lock, [node()], 5_000)
      catch
        :exit, _reason -> false
      end

    fresh =
      try do
        key = {__MODULE__, :reported}
        reported = :persistent_term.get(key, %{})
        fresh = problems -- Map.get(reported, source, [])

        # Without the lock another reporter owns the bookkeeping: say what is fresh
        # here but record nothing, so the problem is not silenced until it changes.
        if locked do
          # A healthy source keeps no entry: storing `[]` for every distinct source would
          # fill the bound with silence and reset it, re-logging staying problems. Past
          # the bound one other entry goes, not every other source's dedup state.
          reported =
            cond do
              problems == [] ->
                Map.delete(reported, source)

              map_size(reported) >= @reported_max and not is_map_key(reported, source) ->
                reported
                |> Map.delete(reported |> Map.keys() |> hd())
                |> Map.put(source, problems)

              true ->
                Map.put(reported, source, problems)
            end

          :persistent_term.put(key, reported)
        end

        fresh
      after
        if locked do
          try do
            :global.del_lock(lock, [node()])
          catch
            :exit, _reason -> :ok
          end
        end
      end

    if locked, do: Enum.each(fresh, fn {level, message} -> Logger.log(level, message) end)
    :ok
  end

  defp ruled(tool, {:ok, decision}), do: Map.put(tool, "decision", decision)
  defp ruled(tool, :error), do: tool

  defp guarded(module, opts) do
    case module.rules(opts) do
      {:ok, rules} when is_map(rules) ->
        if Enum.all?(rules, fn {name, decision} -> is_binary(name) and decision in @decisions end),
           do: {:ok, rules},
           else: {:error, :malformed}

      {:error, reason} ->
        {:error, reason}

      _other ->
        {:error, :malformed}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
