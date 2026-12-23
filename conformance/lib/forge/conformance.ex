# Origin: forge
defmodule Forge.Conformance do
  @moduledoc """
  Replays a transcript against a core: events in, effects out (SPEC section 4).

  A transcript is a JSON Lines file. Each line that is not blank is one step, an object with
  exactly two keys: `"event"`, the event to send, and `"effects"`, the list of effects that
  the core must answer with, in order. The event and every effect have a string `"type"`.
  """

  defmodule Core do
    @moduledoc "What a core under test offers to the harness."

    @callback new() :: state :: term()
    @callback step(state :: term(), event :: map()) :: {state :: term(), effects :: [map()]}
  end

  @type transcript_step :: %{line: pos_integer(), event: map(), effects: [map()]}
  @type mismatch :: %{line: pos_integer(), expected: [map()], actual: [map()]}

  @doc "Reads a transcript. An empty or malformed one is an error, never a pass."
  @spec load(Path.t()) :: {:ok, [transcript_step(), ...]} | {:error, String.t()}
  def load(path) do
    with {:ok, text} <- File.read(path),
         {:ok, [_ | _] = steps} <- parse(text) do
      {:ok, steps}
    else
      {:ok, []} -> {:error, "#{path}: no steps"}
      {:error, {line, reason}} -> {:error, "#{path}:#{line}: #{reason}"}
      {:error, reason} -> {:error, "#{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc "Sends each event to `core` in turn and stops at the first answer that differs."
  @spec run([transcript_step(), ...], module()) :: :ok | {:error, mismatch()}
  def run([_ | _] = steps, core) do
    steps
    |> Enum.reduce_while(core.new(), fn %{event: event, effects: expected} = step, state ->
      case core.step(state, event) do
        {next, ^expected} ->
          {:cont, next}

        {_, actual} ->
          {:halt, {:mismatch, %{line: step.line, expected: expected, actual: actual}}}
      end
    end)
    |> case do
      {:mismatch, mismatch} -> {:error, mismatch}
      _state -> :ok
    end
  end

  defp parse(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {line, _} -> String.trim(line) == "" end)
    |> Enum.reduce_while({:ok, []}, fn {line, number}, {:ok, steps} ->
      case parse_step(line) do
        {:ok, step} -> {:cont, {:ok, [Map.put(step, :line, number) | steps]}}
        {:error, reason} -> {:halt, {:error, {number, reason}}}
      end
    end)
    |> case do
      {:ok, steps} -> {:ok, Enum.reverse(steps)}
      error -> error
    end
  end

  defp parse_step(line) do
    case JSON.decode(line) do
      {:ok, %{"event" => event, "effects" => effects} = step}
      when map_size(step) == 2 and is_list(effects) ->
        if Enum.all?([event | effects], &typed?/1),
          do: {:ok, %{event: event, effects: effects}},
          else: {:error, "the event and each effect need a string \"type\""}

      {:ok, _} ->
        {:error, "a step is an object with \"event\" and a list of \"effects\""}

      {:error, _} ->
        {:error, "not JSON"}
    end
  end

  defp typed?(%{"type" => type}), do: is_binary(type)
  defp typed?(_), do: false
end
