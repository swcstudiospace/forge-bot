# Origin: wanda
defmodule Wanda.Compaction do
  @moduledoc """
  The host's part of compaction: what the messages of a context weigh, and what a `compacted`
  entry of the journal does to them. The core plans from kinds and sizes alone; this carries a
  plan out. Everything here is pure, so that a journal read again gives the same context.

  A context here is without its system row, which is never changed.
  """

  # The most bytes of each end of a text that is kept when it is trimmed.
  @excerpt 384
  @gap " … "
  # An excerpt is never longer than this, so a text that is not longer is left as it is.
  @excerpted 2 * @excerpt + byte_size(@gap)

  # The longest string, and the longest key, that stays in a result whose body is removed, and the
  # most fields that do.
  @short 64
  @fields 16
  @offsets ~w(job stdout_next stderr_next)

  # How much of a call's arguments, and of one input, a fallback summary shows at the most.
  @fallback_args 200
  @fallback_input 2_048

  @doc "What a term weighs, in tokens: a quarter of its size in the external format."
  @spec tokens(term()) :: non_neg_integer()
  def tokens(term), do: div(:erlang.external_size(term) + 3, 4)

  @doc """
  The messages as the core plans them, `[kind, tokens]` each. A tool result is `x`, useless, when a
  later `ok` result answers a call with the same name and arguments. The result of a job read is
  never useless: it holds only the output that is new.
  """
  @spec shape([map()]) :: [[String.t() | non_neg_integer()]]
  def shape(messages) do
    {keyed, _calls} =
      Enum.map_reduce(messages, %{}, fn
        %{"role" => "assistant", "calls" => calls} = message, _calls ->
          {{message, nil}, Map.new(calls, &{&1["id"], question(&1)})}

        %{"role" => "tool", "id" => id} = message, calls ->
          {{message, calls[id]}, calls}

        message, calls ->
          {{message, nil}, calls}
      end)

    {shape, _later} =
      keyed
      |> Enum.reverse()
      |> Enum.reduce({[], MapSet.new()}, fn {message, key}, {shape, later} ->
        row = [kind(message, key != nil and MapSet.member?(later, key)), tokens(message)]
        replaces? = key != nil and message["status"] == "ok"
        {[row | shape], if(replaces?, do: MapSet.put(later, key), else: later)}
      end)

    shape
  end

  # What a call asked, or `nil` when no later call can ask it again: each read of a job gives other
  # output, and trimming leaves too little of the arguments to tell.
  defp question(%{"name" => name}) when name in ["job_poll", "job_wait"], do: nil

  defp question(%{"name" => name, "args" => args}),
    do: if(trimmed_args?(args), do: nil, else: {name, args})

  defp kind(%{"role" => role}, _useless) when role in ["user", "notice"], do: "u"
  defp kind(%{"role" => "assistant"}, _useless), do: "a"
  defp kind(%{"role" => "summary"}, _useless), do: "s"
  defp kind(%{"role" => "tool"}, true), do: "x"
  defp kind(%{"role" => "tool"}, false), do: "t"

  @doc "What to drop and trim of a range whose cut is left out: its results and its replies."
  @spec uncut([map()], non_neg_integer(), non_neg_integer()) ::
          {[non_neg_integer()], [non_neg_integer()]}
  def uncut(messages, from, to) do
    range = messages |> Enum.with_index() |> Enum.slice(from, to - from)
    results = for {%{"role" => "tool"}, index} <- range, do: index
    replies = for {%{"role" => "assistant"}, index} <- range, do: index
    shrinking(messages, results, replies)
  end

  @doc "Of the indices to drop and to trim, those whose message `rewrite/2` would make smaller."
  @spec shrinking([map()], [non_neg_integer()], [non_neg_integer()]) ::
          {[non_neg_integer()], [non_neg_integer()]}
  def shrinking(messages, drop, trim) do
    rows = List.to_tuple(messages)

    shrinks = fn indices, change ->
      Enum.filter(indices, fn index ->
        message = elem(rows, index)
        tokens(change.(message)) < tokens(message)
      end)
    end

    {shrinks.(drop, &drop/1), shrinks.(trim, &trim/1)}
  end

  @doc """
  The messages, newest first, as a `compacted` entry leaves them. An index or a cut outside the
  list raises: no session writes one.
  """
  @spec rewrite([map()], map()) :: [map()]
  def rewrite(newest_first, %{"cut" => [from, to], "summary" => summary})
      when is_integer(from) and is_integer(to) and from >= 0 and from < to and is_binary(summary) do
    messages = Enum.reverse(newest_first)

    if to > length(messages), do: raise(ArgumentError, "a cut outside the context")

    {head, rest} = Enum.split(messages, from)
    {range, tail} = Enum.split(rest, to - from)

    Enum.reverse(head ++ [summary_row(range, summary) | kept(range, tail)] ++ tail)
  end

  def rewrite(newest_first, %{"drop" => drop, "trim" => trim}) do
    count = length(newest_first)
    drop = indices(drop, count)
    trim = indices(trim, count)

    newest_first
    |> Enum.reverse()
    |> Enum.with_index()
    |> Enum.reduce([], fn {message, index}, newest_first ->
      message = if MapSet.member?(drop, index), do: drop(message), else: message
      message = if MapSet.member?(trim, index), do: trim(message), else: message
      [message | newest_first]
    end)
  end

  defp indices(list, count) do
    if not Enum.all?(list, &(is_integer(&1) and &1 >= 0 and &1 < count)),
      do: raise(ArgumentError, "an index outside the context")

    MapSet.new(list)
  end

  defp summary_row(range, summary),
    do: %{"role" => "summary", "content" => summary, "jobs" => jobs(range)}

  @doc """
  Whether cutting the messages from `from` up to `to` frees more than `budget` tokens, counting
  what `rewrite/2` keeps of them.
  """
  @spec cut_shrinks?([map()], non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          boolean()
  def cut_shrinks?(messages, from, to, budget) do
    {range, tail} = messages |> Enum.drop(from) |> Enum.split(to - from)
    # The summary's row weighs its offsets as well as its text, which the budget bounds.
    weight(range) - weight(kept(range, tail)) > budget + tokens(summary_row(range, ""))
  end

  defp weight(messages), do: Enum.reduce(messages, 0, &(tokens(&1) + &2))

  # What of a cut range stays after its summary: the notices, and the latest input of the operator
  # when none after the range says what is being worked on.
  defp kept(range, tail) do
    latest =
      if not Enum.any?(tail, &operator?/1),
        do: range |> Enum.reverse() |> Enum.find(&operator?/1)

    Enum.filter(range, &(&1["role"] == "notice" or (latest != nil and &1 === latest)))
  end

  defp operator?(%{"role" => "user"} = message), do: message["source"] != "runtime"
  defp operator?(_message), do: false

  # Where the output of each job had been read to, the last word of the range on it.
  defp jobs(range) do
    Enum.reduce(range, %{}, fn
      %{"role" => "summary", "jobs" => jobs}, known ->
        Map.merge(known, jobs)

      %{
        "role" => "tool",
        "name" => name,
        "content" => %{"job" => job, "stdout_next" => stdout, "stderr_next" => stderr}
      },
      known
      when name in ["job_poll", "job_wait"] and is_integer(stdout) and is_integer(stderr) ->
        Map.put(known, job, %{"stdout_next" => stdout, "stderr_next" => stderr})

      _message, known ->
        known
    end)
  end

  defp drop(%{"role" => "tool", "id" => id, "content" => content} = message) do
    note =
      "dropped to fit the context window; history_search " <>
        JSON.encode!(%{"id" => id}) <> " returns it"

    case content do
      %{"dropped" => ^note} -> message
      _whole -> %{message | "content" => Map.put(short_fields(content), "dropped", note)}
    end
  end

  defp drop(message), do: message

  defp trim(%{"role" => "tool", "content" => content} = message) do
    with false <- removed?(content),
         {:ok, excerpt} <- excerpt(text(content)),
         trimmed = Map.put(short_fields(content), "trimmed", excerpt),
         true <- tokens(trimmed) < tokens(content) do
      %{message | "content" => trimmed}
    else
      _as_it_is -> message
    end
  end

  defp trim(%{"role" => "assistant", "text" => text, "calls" => calls} = message),
    do: %{message | "text" => trim_text(text), "calls" => Enum.map(calls, &trim_call/1)}

  defp trim(message), do: message

  defp trim_text(text) when is_binary(text) do
    case excerpt(text) do
      {:ok, excerpt} -> excerpt
      :short -> text
    end
  end

  defp trim_text(none), do: none

  defp trim_call(%{"args" => args} = call) do
    with false <- trimmed_args?(args),
         {:ok, excerpt} <- excerpt(JSON.encode!(args)),
         trimmed = %{"trimmed" => excerpt},
         true <- tokens(trimmed) < tokens(args) do
      %{call | "args" => trimmed}
    else
      _as_it_is -> call
    end
  end

  # Whether a result's content has already given up its body, so that it is not cut down again.
  defp removed?(%{"dropped" => "dropped to fit the context window; " <> _}), do: true
  defp removed?(%{"trimmed" => excerpt}), do: excerpt?(excerpt)
  defp removed?(_content), do: false

  defp trimmed_args?(%{"trimmed" => excerpt} = args) when map_size(args) == 1,
    do: excerpt?(excerpt)

  defp trimmed_args?(_args), do: false

  defp excerpt?(value),
    do: is_binary(value) and byte_size(value) <= @excerpted and String.contains?(value, @gap)

  # As a journal read again gives them, atom keys and atoms as their strings, and sorted before
  # the limit, so that the same fields are kept before and after a restart.
  defp short_fields(%{} = content) do
    content
    |> Enum.map(fn {key, value} -> {to_string(key), written(value)} end)
    |> Enum.filter(fn {key, value} -> byte_size(key) <= @short and short?(value) end)
    # Where a job had been read to is never among the fields left out.
    |> Enum.sort_by(fn {key, _value} -> {key not in @offsets, key} end)
    |> Enum.take(@fields)
    |> Map.new()
  end

  defp short_fields(_content), do: %{}

  defp written(value) when value in [nil, true, false], do: value
  defp written(value) when is_atom(value), do: Atom.to_string(value)
  defp written(value), do: value

  defp short?(value) when is_binary(value), do: byte_size(value) <= @short
  defp short?(value), do: is_integer(value) or is_boolean(value) or is_nil(value)

  # Both ends of a text that is longer than the two of them together.
  defp excerpt(text) when byte_size(text) <= @excerpted, do: :short

  defp excerpt(text) do
    from = next_character(text, byte_size(text) - @excerpt)
    tail = binary_part(text, from, byte_size(text) - from)
    {:ok, bound(text, @excerpt) <> @gap <> tail}
  end

  @doc """
  A summary made without a model: that earlier rounds were removed and how to read them, then what
  was asked, by whom, and each call with how it ended, in `max_bytes` at the most. When not all of
  it fits, the oldest calls are left out first, and what is left out is counted.
  """
  @spec fallback([map()], non_neg_integer()) :: String.t()
  def fallback(range, max_bytes) do
    head =
      "Earlier rounds were removed to fit the context window; history_search recovers them."

    input_bytes = min(div(max_bytes, 4), @fallback_input)

    {lines, _calls} =
      Enum.flat_map_reduce(range, %{}, fn
        %{"role" => "user", "content" => content} = message, calls ->
          said = if operator?(message), do: "operator asked: ", else: "runtime said: "
          {[{:input, bound(said <> JSON.encode!(content), input_bytes)}], calls}

        %{"role" => "summary", "content" => content}, calls ->
          {[{:summary, "earlier summary: " <> bound(JSON.encode!(content), div(max_bytes, 2))}],
           calls}

        %{"role" => "assistant", "calls" => made}, _calls ->
          {[], Map.new(made, &{&1["id"], &1})}

        %{"role" => "tool", "id" => id, "name" => name, "status" => status}, calls ->
          args =
            case calls do
              %{^id => %{"args" => args}} -> " " <> bound(JSON.encode!(args), @fallback_args)
              _none -> ""
            end

          {[{:call, "called: " <> name <> args <> " -> " <> status}], calls}

        _message, calls ->
          {[], calls}
      end)

    whole = Enum.join([head | Enum.map(lines, &elem(&1, 1))], "\n")

    if byte_size(whole) <= max_bytes,
      do: whole,
      else: bound(Enum.join([head | newest(lines, head, max_bytes)], "\n"), max_bytes)
  end

  # The lines that fit beside the head, in their order, after a count of those left out. An earlier
  # summary is taken first, then the inputs and then the calls, of each the newest first. An input
  # that does not fit is passed over; from the first call that does not, no older one is taken.
  defp newest(lines, head, max_bytes) do
    count = length(lines)
    room = max_bytes - byte_size(head) - byte_size(left_out(count)) - 1

    taken =
      lines
      |> Enum.with_index()
      |> Enum.sort_by(fn {{kind, _line}, index} -> {rank(kind), -index} end)
      |> Enum.reduce_while({room, MapSet.new()}, fn {{kind, line}, index}, {room, taken} ->
        cond do
          byte_size(line) < room ->
            {:cont, {room - byte_size(line) - 1, MapSet.put(taken, index)}}

          kind == :call ->
            {:halt, {room, taken}}

          true ->
            {:cont, {room, taken}}
        end
      end)
      |> elem(1)

    kept =
      for {{_kind, line}, index} <- Enum.with_index(lines), MapSet.member?(taken, index), do: line

    [left_out(count - MapSet.size(taken)) | kept]
  end

  defp rank(:summary), do: 0
  defp rank(:input), do: 1
  defp rank(:call), do: 2

  defp left_out(count), do: "steps left out: #{count}"

  @doc "The start of a text, `max_bytes` at the most, cut between characters."
  @spec bound(String.t(), non_neg_integer()) :: String.t()
  def bound(text, max_bytes) when byte_size(text) <= max_bytes, do: text
  def bound(text, max_bytes), do: binary_part(text, 0, character_start(text, max_bytes))

  # The nearest offset at or before `at`, or at or after it, at which a character starts.
  defp character_start(text, at) do
    if at > 0 and continuation?(text, at), do: character_start(text, at - 1), else: at
  end

  defp next_character(text, at) do
    if at < byte_size(text) and continuation?(text, at),
      do: next_character(text, at + 1),
      else: at
  end

  defp continuation?(text, at), do: Bitwise.band(:binary.at(text, at), 0xC0) == 0x80

  defp text(value) when is_binary(value), do: value
  defp text(value), do: JSON.encode!(value)
end
