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
  A path as the guest takes it, by its text alone, so that two spellings of it are one name.
  Nothing in it, such as a `~`, is read as anything but a name. Links are not followed, so a file
  reached through one has another name; the hash of what was shown still guards a change to it.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(path) do
    # A backslash is a name character on the guest, not a separator: folding
    # it to `/` would conflate two distinct files.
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
    |> Enum.flat_map(&files/1)
    |> Enum.filter(&match?(%{"path" => ^wanted}, &1))
    |> Enum.reduce(%{}, &add/2)
  end

  @doc """
  Where the output of a job that the model has already been given ends, for each stream. Only
  results before the last reply count, besides an earlier call in that reply that has answered:
  a result of the call itself, or of a call after it, has not been given to the model yet. With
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
    {since, from_reply} = Enum.split_while(newest, &(&1["role"] != "assistant"))
    earlier = earlier_calls(from_reply, id)
    prior = prior_messages(newest, from_reply)
    default = %{stdout: 0, stderr: 0}

    seen =
      given_from_earlier(since, earlier, job) ||
        Enum.find_value(prior, default, &given(&1, job))

    if repeat?(since, earlier, job), do: Map.put(seen, :repeat, true), else: seen
  end

  # With no reply in the context every message is before the call; with one, only what came
  # before it is counted as shown, as in `versions/2`.
  defp prior_messages(newest, []), do: newest
  defp prior_messages(_newest, [_reply | before_reply]), do: before_reply

  # The calls before `id` in the last reply, or nil when `id` is not one of them.
  defp earlier_calls([%{"calls" => calls} | _], id) when is_binary(id) and is_list(calls) do
    case Enum.split_while(calls, &(&1["id"] != id)) do
      {earlier, [_this | _]} -> earlier
      _not_in_the_reply -> nil
    end
  end

  defp earlier_calls(_from_reply, _id), do: nil

  # The newest result after the reply from an earlier call that read this job. A result of any
  # other call, the call itself included, does not move where this call starts.
  defp given_from_earlier(since, earlier, job) do
    ids =
      for call <- earlier || [],
          reads?(call, job),
          is_binary(call["id"]),
          into: MapSet.new(),
          do: call["id"]

    if MapSet.size(ids) == 0,
      do: nil,
      else: Enum.find_value(since, &given_earlier(&1, job, ids))
  end

  defp given_earlier(%{"id" => id} = message, job, ids) when is_binary(id) do
    if MapSet.member?(ids, id), do: given(message, job)
  end

  defp given_earlier(%{"call_id" => id} = message, job, ids) when is_binary(id) do
    if MapSet.member?(ids, id), do: given(message, job)
  end

  defp given_earlier(_message, _job, _ids), do: nil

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

  defp given(_message, _job), do: nil

  # Only binary ids name a call: a missing id (nil) must never collide with another.
  # Tool rows carry the call's id as `"id"` (`Wanda.Projection` takes it from the
  # result row); `"call_id"` is kept for rows that spell it so. Only tool rows count.
  defp repeat?(since, earlier, job) do
    answered =
      for message <- since,
          message["role"] == "tool",
          answered_id <- [message["id"], message["call_id"]],
          is_binary(answered_id),
          into: MapSet.new(),
          do: answered_id

    # An earlier look that answered as a repeat itself gave no offsets, so a later
    # look in the same reply is a repeat too, even when this call's context was
    # rebuilt after the first look answered: starting from the first look's
    # offsets would give its output again.
    offsetless =
      for message <- since,
          message["role"] == "tool",
          is_binary(message["id"] || message["call_id"]),
          given(message, job) == nil,
          into: MapSet.new(),
          do: message["id"] || message["call_id"]

    Enum.any?(
      earlier || [],
      &(reads?(&1, job) and is_binary(&1["id"]) and
          (not MapSet.member?(answered, &1["id"]) or
             MapSet.member?(offsetless, &1["id"])))
    )
  end

  defp reads?(%{"name" => name, "args" => %{"job" => job}}, job),
    do: name in ["job_poll", "job_wait"]

  defp reads?(_call, _job), do: false

  # Newest first: what is read from it does not depend on the order.
  defp before_last_reply(context) do
    context
    |> Enum.reverse()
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
