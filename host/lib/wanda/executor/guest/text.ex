# Origin: wanda
defmodule Wanda.Executor.Guest.Text do
  @moduledoc """
  A text file as lines, each with the end that it has, so that what an edit does not change is
  written back byte for byte.
  """

  @bom <<0xEF, 0xBB, 0xBF>>
  # The longest line that is shown whole.
  @shown_line 2_000
  # The longest text that is looked for forgivingly.
  @forgiven_lines 1_000
  # The most line comparisons that one forgiving search may cost.
  @compare_budget 4_000_000

  @enforce_keys [:bom, :lines]
  defstruct @enforce_keys

  @typedoc "A line without its end, and the end: `\\n`, `\\r\\n`, or none for a last line."
  @type line :: {binary(), String.t()}
  @type t :: %__MODULE__{bom: boolean(), lines: [line()]}
  @type change :: {first :: non_neg_integer(), last :: non_neg_integer(), [binary()]}

  @spec split(binary()) :: t()
  def split(data) do
    {bom, body} =
      case data do
        @bom <> rest -> {true, rest}
        _plain -> {false, data}
      end

    %__MODULE__{bom: bom, lines: ended(body)}
  end

  defp ended(""), do: []

  defp ended(body) do
    parts = :binary.split(body, "\n", [:global])
    {whole, [last]} = Enum.split(parts, -1)
    lines = Enum.map(whole, &with_end/1)
    if last == "", do: lines, else: lines ++ [{last, ""}]
  end

  defp with_end(part) do
    size = byte_size(part) - 1

    case part do
      <<content::binary-size(^size), ?\r>> -> {content, "\r\n"}
      content -> {content, "\n"}
    end
  end

  @doc "The lines of `text`, without the `\\n` that ends each."
  @spec lines(binary()) :: [binary()]
  def lines(""), do: []

  def lines(text) do
    parts = :binary.split(text, "\n", [:global])
    if String.ends_with?(text, "\n"), do: Enum.drop(parts, -1), else: parts
  end

  @spec join(t()) :: binary()
  def join(%__MODULE__{bom: bom, lines: lines}) do
    body = IO.iodata_to_binary(Enum.map(lines, fn {content, ending} -> [content, ending] end))
    if bom, do: @bom <> body, else: body
  end

  @doc """
  Replaces the lines from `first` up to `last`, counted from 0, of each change with its new lines.
  The changes are in the order of the file and do not overlap. New lines end as the first line that
  they replace does, or as their neighbour, and a file whose last line had no end keeps it so.
  Gives the new text and, for each change, where its lines are now and how many they are.
  """
  @spec splice(t(), [change()]) :: {t(), [{non_neg_integer(), non_neg_integer()}]}
  def splice(%__MODULE__{lines: lines} = text, changes) do
    final = lines == [] or elem(List.last(lines), 1) != ""
    common = common_end(lines)

    {done, rest, _at, placed, _shift, _previous} =
      Enum.reduce(changes, {[], lines, 0, [], 0, nil}, &change(&1, &2, common, final))

    all = Enum.concat(Enum.reverse([rest | done]))
    {%{text | lines: close(all, common)}, Enum.reverse(placed)}
  end

  # One step of `splice/2`: the lines before the change are kept and its own take the place of
  # those it replaces.
  defp change({first, last, new}, {done, rest, at, placed, shift, previous}, common, final) do
    {kept, rest} = Enum.split(rest, first - at)
    {replaced, rest} = Enum.split(rest, last - first)

    previous = List.last(kept) || previous
    ending = end_of(List.first(replaced) || previous || List.first(rest), common)
    new = Enum.map(new, &{strip(&1, ending), ending})
    # A new last line of a file that ended without a newline ends without one too.
    new = if rest == [] and not final, do: unended(new), else: new

    placed = [{first + shift, length(new)} | placed]
    shift = shift + length(new) - (last - first)
    {[new, kept | done], rest, last, placed, shift, List.last(new) || previous}
  end

  defp unended(lines),
    do: List.update_at(lines, -1, fn {content, _ending} -> {content, ""} end)

  # A line that was the last one and had no end gets one when a line now follows it.
  defp close([], _common), do: []
  defp close([last], _common), do: [last]
  defp close([{content, ""} | rest], common), do: [{content, common} | close(rest, common)]
  defp close([line | rest], common), do: [line | close(rest, common)]

  defp end_of({_content, ending}, _common) when ending != "", do: ending
  defp end_of(_line, common), do: common

  defp common_end(lines) do
    crlf = Enum.count(lines, &match?({_content, "\r\n"}, &1))
    lf = Enum.count(lines, &match?({_content, "\n"}, &1))
    if crlf > lf, do: "\r\n", else: "\n"
  end

  # A new line that is given with the `\r` of its end does not get a second one.
  defp strip(content, "\r\n"), do: String.replace_suffix(content, "\r", "")
  defp strip(content, _ending), do: content

  @doc """
  A line, without its end, as it is shown, and whether that is all of it. One that ends in a `\\r`
  of its own is not shown whole.
  """
  @spec show(binary()) :: {String.t(), boolean()}
  def show(line) do
    plain = String.replace_suffix(line, "\r", "")

    if byte_size(plain) <= @shown_line do
      {String.replace_invalid(plain), plain == line and String.valid?(line)}
    else
      {String.replace_invalid(binary_part(plain, 0, @shown_line)) <> " [line cut]", false}
    end
  end

  @doc "Whether the bytes are UTF-8, but for a character that the end of them cuts."
  @spec text?(binary(), boolean()) :: boolean()
  def text?(data, cut) do
    case :unicode.characters_to_binary(data) do
      text when is_binary(text) -> true
      {:incomplete, _text, _rest} -> cut
      _not_text -> false
    end
  end

  @doc """
  Where the lines of `old` are in `lines`, if they are there once when white space at the ends of
  lines is not compared, or once with one same indentation more or less than `old` has. Gives the
  first line counted from 0, how many lines and what to do to each new line to fit the indentation.

  `:too_costly` says that even the rarest line of `old` is in so many places that looking at each
  would take too long.
  """
  @spec find([binary()], binary()) ::
          {:ok, non_neg_integer(), pos_integer(), (binary() -> {:ok, binary()} | :error)}
          | {:error, :not_found | :ambiguous | :too_costly}
  def find(lines, old) do
    wanted = old |> lines() |> Enum.map(&String.trim_trailing/1)
    count = length(wanted)

    if count > @forgiven_lines or Enum.all?(wanted, &(&1 == "")) do
      {:error, :not_found}
    else
      lines = Enum.map(lines, &String.trim_trailing/1)

      with {:ok, starts} <- starts(lines, wanted, count),
           do: matched(starts, lines, wanted, count)
    end
  end

  # As they are first, and only then with another indentation.
  defp matched(starts, lines, wanted, count) do
    same = fn tail -> if List.starts_with?(tail, wanted), do: &{:ok, &1} end

    case search(starts, lines, 0, same, []) do
      {:error, :not_found} -> indented(starts, lines, wanted, count)
      found -> counted(found, count)
    end
  end

  # The places where `old` can start at all. Either way of matching needs every line to be the same
  # but for the white space before it, so only the places of one line of `old` need to be looked
  # at: its rarest one.
  defp starts(lines, wanted, count) do
    bare = Enum.map(lines, &String.trim_leading/1)
    seen = Enum.frequencies(bare)

    {anchor, offset} =
      wanted
      |> Enum.with_index()
      |> Enum.reject(fn {line, _index} -> line == "" end)
      |> Enum.map(fn {line, index} -> {String.trim_leading(line), index} end)
      |> Enum.min_by(fn {line, _index} -> Map.get(seen, line, 0) end)

    if Map.get(seen, anchor, 0) * count > @compare_budget do
      {:error, :too_costly}
    else
      {:ok, for({^anchor, at} <- Enum.with_index(bare), at >= offset, do: at - offset)}
    end
  end

  defp indented(starts, lines, wanted, count) do
    # The first line with text says by how much each window is indented.
    index = Enum.find_index(wanted, &(&1 != ""))
    want = Enum.at(wanted, index)

    shifted = fn tail ->
      with have when is_binary(have) <- Enum.at(tail, index),
           {way, prefix} <- difference(have, want),
           true <- shifted?(tail, wanted, way, prefix) do
        fit(way, prefix)
      else
        _otherwise -> nil
      end
    end

    starts |> search(lines, 0, shifted, []) |> counted(count)
  end

  # Looks at the tail of the lines at each start in turn, without copying them, and stops at a
  # second match. The starts are in order.
  defp search(_starts, _tail, _at, _match, [_, _ | _]), do: {:error, :ambiguous}

  defp search([], _tail, _at, _match, found) do
    case found do
      [{at, fit}] -> {:ok, at, fit}
      [] -> {:error, :not_found}
    end
  end

  defp search([start | starts], tail, at, match, found) do
    tail = Enum.drop(tail, start - at)

    case match.(tail) do
      nil -> search(starts, tail, start, match, found)
      fit -> search(starts, tail, start, match, [{start, fit} | found])
    end
  end

  defp counted({:ok, at, fit}, count), do: {:ok, at, count, fit}
  defp counted(error, _count), do: error

  # Whether every line differs from what was asked for by the same indentation.
  defp shifted?(_tail, [], _way, _prefix), do: true
  defp shifted?([], _wanted, _way, _prefix), do: false

  defp shifted?([have | tail], [want | wanted], way, prefix),
    do: line_shifted?(have, want, way, prefix) and shifted?(tail, wanted, way, prefix)

  defp line_shifted?(have, "", _way, _prefix), do: have == ""
  defp line_shifted?(have, want, :more, prefix), do: have == prefix <> want
  defp line_shifted?(have, want, :less, prefix), do: want == prefix <> have

  defp difference(have, want) do
    cond do
      prefix = prefix_of(have, want) -> {:more, prefix}
      prefix = prefix_of(want, have) -> {:less, prefix}
      true -> nil
    end
  end

  # The white space that makes `short` into `long`.
  defp prefix_of(long, short) do
    size = byte_size(long) - byte_size(short)

    with true <- size > 0 and short != "" and String.ends_with?(long, short),
         prefix = binary_part(long, 0, size),
         "" <- String.trim(prefix) do
      prefix
    else
      _otherwise -> nil
    end
  end

  defp fit(:more, prefix) do
    fn
      "" -> {:ok, ""}
      line -> {:ok, prefix <> line}
    end
  end

  defp fit(:less, prefix) do
    fn line ->
      cond do
        String.trim(line) == "" -> {:ok, ""}
        String.starts_with?(line, prefix) -> {:ok, String.replace_prefix(line, prefix, "")}
        true -> :error
      end
    end
  end
end
