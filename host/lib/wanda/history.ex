# Origin: wanda
defmodule Wanda.History do
  @moduledoc """
  `history_search`, the host's own tool: it looks up what compaction took out of the model's
  context. A host with a window offers `declaration/0`. The executor never sees it.

  It reads the session's journal without the `compacted` entries, so every message is there as it
  was first. A message's row is its place among those messages, from 0.
  """

  alias Wanda.{Journal, Projection}

  @name "history_search"
  @max_query 256
  @max_id 4_096
  @max_offset 1_000_000_000
  @max_matches 20
  @max_page 8_000
  @max_name 256
  @before 80
  @following 160

  @spec name() :: String.t()
  def name, do: @name

  @spec declaration() :: map()
  def declaration do
    %{
      "name" => @name,
      "class" => "read",
      "decision" => "allow",
      "required" => [],
      "description" =>
        "Searches the whole history of this session, including what was dropped, trimmed or " <>
          "summarised to fit the context window. Give one of `query`, `row` or `id`.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" => "Text to find, as written, in any case"
          },
          "row" => %{"type" => "integer", "description" => "The row of the message to read"},
          "id" => %{
            "type" => "string",
            "description" => "The call or input id of the message to read"
          },
          "offset" => %{
            "type" => "integer",
            "description" =>
              "With `query`, how many matches to skip. With `row` or `id`, the byte to read from"
          }
        }
      }
    }
  end

  @doc """
  Answers one call from the journal in the session's directory. Each answer reads the whole
  journal, so calls for one directory are answered one at a time.
  """
  @spec run(term(), Path.t()) :: {:ok, map()} | {:error, String.t()}
  def run(args, dir) do
    with {:ok, asked, offset} <- asked(args) do
      # The lock of a caller that dies is given up.
      :global.trans({{__MODULE__, dir}, self()}, fn -> look_up(asked, offset, dir) end, [node()])
    end
  end

  defp look_up(asked, offset, dir) do
    with {:ok, messages} <- messages(dir), do: answer(asked, offset, messages)
  end

  # A model may give `null` for what it leaves out.
  defp asked(args) when is_map(args) do
    args = Map.reject(args, fn {_key, value} -> is_nil(value) end)
    offset = Map.get(args, "offset", 0)

    with true <- is_integer(offset) and offset >= 0 and offset <= @max_offset,
         [{key, value}] <- args |> Map.take(["query", "row", "id"]) |> Map.to_list(),
         true <- sound?(key, value) do
      {:ok, {key, value}, offset}
    else
      _other -> refused()
    end
  end

  defp asked(_args), do: refused()

  defp sound?("query", query), do: text?(query, @max_query)
  defp sound?("row", row), do: is_integer(row) and row >= 0
  defp sound?("id", id), do: text?(id, @max_id)

  defp text?(value, most),
    do: is_binary(value) and byte_size(value) in 1..most and String.valid?(value)

  defp refused,
    do:
      {:error,
       "give one of `query` (a string of 1 to #{@max_query} bytes), `row` (an integer from 0) " <>
         "or `id` (a string of 1 to #{@max_id} bytes), and if wanted `offset` (an integer from " <>
         "0 to #{@max_offset})"}

  defp messages(dir) do
    with {:ok, commits} <- Journal.read(dir),
         {:ok, state} <- commits |> Enum.map(&uncompacted/1) |> Projection.load() do
      {:ok, state |> Projection.context() |> Enum.reject(&(&1["role"] == "system"))}
    else
      {:error, _reason} -> {:error, "the history cannot be read"}
    end
  end

  defp uncompacted(commit),
    do: %{commit | entries: Enum.reject(commit.entries, &match?(%{"kind" => "compacted"}, &1))}

  defp answer({"query", query}, offset, messages) do
    pattern = Regex.compile!(Regex.escape(query), "iu")

    found =
      for {message, row} <- Enum.with_index(messages),
          text = searched(message),
          [{at, length}] <- [Regex.run(pattern, text, return: :index)],
          do: {message, row, text, at, length}

    matches = found |> Enum.drop(offset) |> Enum.take(@max_matches) |> Enum.map(&match/1)
    {:ok, %{"matches" => matches, "total" => length(found)}}
  end

  defp answer({"row", row}, offset, messages) do
    case Enum.at(messages, row) do
      nil -> {:error, "there is no row #{row}: the history has #{length(messages)} rows"}
      message -> page(message, row, offset, messages)
    end
  end

  # A provider may use a call id again in a later turn: the latest is given.
  defp answer({"id", id}, offset, messages) do
    messages
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find(fn {message, _row} -> message["id"] == id end)
    |> case do
      nil -> {:error, "no message has that id"}
      {message, row} -> page(message, row, offset, messages)
    end
  end

  defp match({message, row, text, at, length}) do
    from = boundary(text, max(at - @before, 0))
    to = boundary(text, min(at + length + @following, byte_size(text)))
    Map.put(header(message, row), "snippet", binary_part(text, from, to - from))
  end

  defp page(message, row, offset, messages) do
    text = shown(message, row, messages)
    size = byte_size(text)

    if offset > size do
      {:error, "the offset is past the end of the message, which has #{size} bytes"}
    else
      from = boundary(text, offset)
      to = boundary(text, min(from + @max_page, size))

      {:ok,
       header(message, row)
       |> Map.put("text", binary_part(text, from, to - from))
       |> Map.put("next_offset", if(to < size, do: to))}
    end
  end

  defp header(message, row) do
    message
    |> Map.take(["role", "id", "name"])
    |> Map.replace_lazy("name", &binary_part(&1, 0, boundary(&1, min(byte_size(&1), @max_name))))
    |> Map.put("row", row)
  end

  # The start of the character that holds the byte at `at`, or the end of the text.
  defp boundary(text, at) when at > 0 and at < byte_size(text) do
    if Bitwise.band(:binary.at(text, at), 0xC0) == 0x80, do: boundary(text, at - 1), else: at
  end

  defp boundary(_text, at), do: at

  # What a query is matched against: the strings as they are, so that quotes and line breaks are
  # found as the model saw them. The tool's own calls and results would match every query.
  defp searched(%{"role" => "tool", "name" => @name}), do: ""
  defp searched(%{"role" => "tool", "content" => content}), do: texts(content)

  defp searched(%{"role" => "assistant", "calls" => calls} = message) do
    calls = Enum.reject(calls, &(&1["name"] == @name))

    Enum.join(
      [texts(message["text"]) | Enum.map(calls, &"#{&1["name"]} #{texts(&1["args"])}")],
      "\n"
    )
  end

  defp searched(message), do: texts(message["content"])

  defp texts(map) when is_map(map),
    do: Enum.map_join(map, "\n", fn {key, value} -> "#{key}: #{texts(value)}" end)

  defp texts(list) when is_list(list), do: Enum.map_join(list, "\n", &texts/1)
  defp texts(value), do: written(value)

  # What a page is cut from: a result comes with the name and arguments of its call.
  defp shown(%{"role" => "tool", "id" => id} = message, row, messages) do
    call =
      messages
      |> Enum.take(row)
      |> Enum.reverse()
      |> Enum.find_value(fn earlier ->
        Enum.find(Map.get(earlier, "calls", []), &(&1["id"] == id))
      end)

    status = Enum.join([message["status"] | List.wrap(message["why"])], ", ")

    "#{message["name"]} #{written(call["args"])} (#{status})\n#{written(message["content"])}"
  end

  defp shown(%{"role" => "assistant", "calls" => calls} = message, _row, _messages),
    do: said(message, calls)

  defp shown(message, _row, _messages), do: written(message["content"])

  defp said(message, calls) do
    lines = Enum.map(calls, &"#{&1["name"]} #{written(&1["args"])}")
    Enum.join([written(message["text"]) | lines], "\n")
  end

  defp written(nil), do: ""
  defp written(text) when is_binary(text), do: text
  defp written(value), do: JSON.encode!(value)
end
