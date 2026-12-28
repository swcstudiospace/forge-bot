# Origin: wanda
defmodule Wanda.Executor.Guest.Shown do
  @moduledoc """
  What a model has been shown, read from its context. Nothing is kept besides the journal, so it
  is the same after a restart, and what leaves the context is no longer counted as shown.

  Only the results of the file tools say what was shown, and only results that came before the
  reply that makes a call: a model cannot have read what it asked for in the same breath. A summary
  that replaced earlier rounds shows no file, and keeps where the output of each job was read to.
  A result without a listing of lines shows them only in its call's arguments, so once those are
  trimmed it shows nothing.
  """

  @typedoc "One version of a file: its full hash and the runs of its lines that were shown."
  @type version :: %{hash: String.t(), ranges: [{pos_integer(), pos_integer()}]}
  @typedoc "The versions of one file that were shown, by their tag."
  @type versions :: %{optional(String.t()) => version()}

  @doc """
  A path as the guest takes it, by its text alone, so that two spellings of it are one name.
  Nothing in it, such as a `~`, is read as anything but a name. Links are not followed, so a file
  reached through one has another name; the hash of what was shown still guards a change to it.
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

  @doc "The versions of the file at `path` that the model knew when it made its last reply."
  @spec versions([map()], String.t()) :: versions()
  def versions(context, path) do
    wanted = normalize(path)

    context
    |> before_last_reply()
    |> Enum.flat_map_reduce(MapSet.new(), fn
      %{"role" => "assistant", "calls" => calls}, _trimmed ->
        {[], MapSet.new(for %{"id" => id, "args" => %{"trimmed" => _}} <- calls, do: id)}

      message, trimmed ->
        {files(message, trimmed), trimmed}
    end)
    |> elem(0)
    |> Enum.filter(&match?(%{"path" => ^wanted}, &1))
    |> Enum.reduce(%{}, &add/2)
  end

  @doc """
  Where the output of a job that the model has already been given ends, for each stream. With
  `repeat`, a call before the call `id` in the same reply reads the job and has not answered yet:
  both start from the same place, so only the first may give the output.
  """
  @spec offsets([map()], String.t(), String.t() | nil) :: %{
          required(:stdout) => non_neg_integer(),
          required(:stderr) => non_neg_integer(),
          optional(:repeat) => true
        }
  def offsets(context, job, id \\ nil) do
    newest = Enum.reverse(context)
    seen = Enum.find_value(newest, %{stdout: 0, stderr: 0}, &given(&1, job))
    if repeat?(newest, job, id), do: Map.put(seen, :repeat, true), else: seen
  end

  defp given(
         %{
           "role" => "tool",
           "name" => name,
           "content" => %{"job" => job, "stdout_next" => stdout, "stderr_next" => stderr}
         },
         job
       )
       when name in ["job_poll", "job_wait"] and is_integer(stdout) and is_integer(stderr),
       do: %{stdout: stdout, stderr: stderr}

  defp given(%{"role" => "summary", "jobs" => jobs}, job) do
    case jobs do
      %{^job => %{"stdout_next" => stdout, "stderr_next" => stderr}} ->
        %{stdout: stdout, stderr: stderr}

      _none ->
        nil
    end
  end

  defp given(_message, _job), do: nil

  defp repeat?(newest, job, id) do
    {since, from_reply} = Enum.split_while(newest, &(&1["role"] != "assistant"))

    with [%{"calls" => calls} | _] <- from_reply,
         {earlier, [_this | _]} <- Enum.split_while(calls, &(&1["id"] != id)) do
      answered = MapSet.new(since, & &1["id"])
      Enum.any?(earlier, &(reads?(&1, job) and not MapSet.member?(answered, &1["id"])))
    else
      _not_in_the_reply -> false
    end
  end

  defp reads?(%{"name" => name, "args" => %{"job" => job}}, job),
    do: name in ["job_poll", "job_wait"]

  defp reads?(_call, _job), do: false

  # Oldest first, so that a result follows the reply that made its call.
  defp before_last_reply(context) do
    context
    |> Enum.reverse()
    |> Enum.drop_while(&(&1["role"] != "assistant"))
    |> Enum.drop(1)
    |> Enum.reverse()
  end

  defp files(
         %{"role" => "tool", "status" => "ok", "name" => name, "content" => content} = message,
         trimmed
       )
       when name in ["read", "edit", "write"] and is_map(content) do
    if not is_map_key(content, "content") and MapSet.member?(trimmed, message["id"]),
      do: [],
      else: [content]
  end

  defp files(
         %{"role" => "tool", "status" => "ok", "name" => "search", "content" => content},
         _trimmed
       ) do
    case content do
      %{"files" => files} when is_list(files) -> files
      _none -> []
    end
  end

  defp files(_message, _trimmed), do: []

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
