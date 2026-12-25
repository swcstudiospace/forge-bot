# Origin: wanda
defmodule Wanda.Executor.Guest.Shown do
  @moduledoc """
  What a model has been shown, read from its context. Nothing is kept besides the journal, so it
  is the same after a restart, and what leaves the context is no longer counted as shown.

  Only the results of the file tools say what was shown, and only results that came before the
  reply that makes a call: a model cannot have read what it asked for in the same breath.
  """

  @typedoc "One version of a file: its full hash and the runs of its lines that were shown."
  @type version :: %{hash: String.t(), ranges: [{pos_integer(), pos_integer()}]}
  @typedoc "The versions of one file that were shown, by their tag."
  @type versions :: %{optional(String.t()) => version()}

  @doc """
  A path as the guest takes it, by its text alone, so that one file has one name. Nothing in it,
  such as a `~`, is read as anything but a name.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(path) do
    names =
      path
      |> String.split("/")
      |> Enum.reduce([], fn
        name, names when name in ["", "."] -> names
        "..", [last | names] when last != ".." -> names
        name, names -> [name | names]
      end)

    case names do
      [] -> "."
      names -> names |> Enum.reverse() |> Enum.join("/")
    end
  end

  @doc """
  The versions of the file at `path` that the model knew when it made its last reply. The context
  is newest first.
  """
  @spec versions([map()], String.t()) :: versions()
  def versions(context, path) do
    wanted = normalize(path)

    context
    |> before_last_reply()
    # Each older message goes in front, so what comes out is oldest first.
    |> Enum.reduce([], &(files(&1) ++ &2))
    |> Enum.filter(&match?(%{"path" => ^wanted}, &1))
    |> Enum.reduce(%{}, &add/2)
  end

  @doc """
  Where the output of a job that the model has already been given ends, for each stream. The
  context is newest first, and is read no further than the last such result.
  """
  @spec offsets([map()], String.t()) :: %{stdout: non_neg_integer(), stderr: non_neg_integer()}
  def offsets(context, job) do
    Enum.find_value(context, %{stdout: 0, stderr: 0}, fn
      %{
        "role" => "tool",
        "name" => name,
        "content" => %{"job" => ^job, "stdout_next" => stdout, "stderr_next" => stderr}
      }
      when name in ["job_poll", "job_wait"] and is_integer(stdout) and is_integer(stderr) ->
        %{stdout: stdout, stderr: stderr}

      _other ->
        nil
    end)
  end

  defp before_last_reply(context) do
    context
    |> Enum.drop_while(&(&1["role"] != "assistant"))
    |> Enum.drop(1)
  end

  defp files(%{"role" => "tool", "status" => "ok", "name" => name, "content" => content})
       when name in ["read", "edit", "write"] and is_map(content),
       do: [content]

  defp files(%{"role" => "tool", "status" => "ok", "name" => "search", "content" => content}) do
    case content do
      %{"files" => files} when is_list(files) -> files
      _none -> []
    end
  end

  defp files(_message), do: []

  defp add(%{"tag" => tag, "hash" => hash, "shown" => shown}, versions)
       when is_binary(tag) and is_binary(hash) and is_list(shown) do
    ranges = for [first, last] <- shown, do: {first, last}
    known = Map.get(versions, tag, %{hash: hash, ranges: []})
    Map.put(versions, tag, %{known | ranges: merge(ranges ++ known.ranges)})
  end

  defp add(_content, versions), do: versions

  @doc "Runs of lines, both ends counted, joined where they overlap or touch, in order."
  @spec merge([{integer(), integer()}]) :: [{integer(), integer()}]
  def merge(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {first, last}, [{start, finish} | rest] when first <= finish + 1 ->
        [{start, max(last, finish)} | rest]

      range, merged ->
        [range | merged]
    end)
    |> Enum.reverse()
  end
end
