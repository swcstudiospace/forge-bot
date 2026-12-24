# Origin: wanda
defmodule Wanda.Executor.Guest.Files do
  @moduledoc """
  The file tools. A result that shows lines of a file says which, with the file's tag and full
  hash, and `Wanda.Executor.Guest.Shown` reads that back before the file is changed.
  """

  require Logger

  alias Wanda.{EditCheck, Guest}
  alias Wanda.Executor.Guest.{Shown, Text}

  # What one result of a read holds, and the largest file that is edited.
  @read_bytes 262_144
  @edit_bytes 1_048_576
  @write_bytes 4_194_304
  @read_lines 2_000
  @most_lines 5_000
  # Lines around a change that its result shows, and the most lines that it shows.
  @around 3
  @snippet_lines 400
  @tag_size 16
  @bom <<0xEF, 0xBB, 0xBF>>
  @parts 256

  def read(%{"path" => path} = args, opts) when is_binary(path) do
    from = Map.get(args, "from", 1)
    limit = Map.get(args, "limit", @read_lines)

    with :ok <- whole_number(from, 1, 100_000_000, "from"),
         :ok <- whole_number(limit, 1, @most_lines, "limit"),
         fields = %{"from_line" => from, "max_lines" => limit, "limit" => @read_bytes},
         {:ok, data, result} <- fetch(opts, path, fields),
         :ok <- readable(data, result["cut"]) do
      window = Text.split(data)

      numbered =
        window.lines
        |> Enum.with_index(from)
        |> Enum.map(fn {{line, _ending}, number} ->
          # Only the first line of a file has a byte order mark to leave out.
          line = if window.bom and number > 1 and number == from, do: @bom <> line, else: line
          {text, whole} = Text.show(line)
          {number, text, whole and not result["cut"]}
        end)

      to = from + length(numbered) - 1

      content = %{
        "path" => Shown.normalize(path),
        "tag" => tag(result["hash"]),
        "hash" => result["hash"],
        "total_lines" => result["total_lines"],
        "from" => from,
        "content" => listing(numbered),
        "shown" => runs(numbered),
        "truncated" => to < result["total_lines"]
      }

      {:ok, content}
    end
  end

  def read(_args, _opts), do: refused("read")

  def list(args, opts) do
    path = Map.get(args, "path", ".")
    limit = Map.get(args, "limit", 1_000)

    with :ok <- string(path, "path"),
         :ok <- whole_number(limit, 1, 10_000, "limit"),
         {:ok, result} <- request(opts, "list", %{"path" => path, "limit" => limit}) do
      entries = Enum.map(result["entries"], &Map.take(&1, ["name", "kind", "size"]))
      listing = %{"entries" => entries, "truncated" => result["truncated"]}
      {:ok, Map.merge(listing, Map.take(result, ["skipped"]))}
    end
  end

  def search(%{"pattern" => pattern} = args, opts) when is_binary(pattern) do
    path = Map.get(args, "path", ".")
    glob = Map.get(args, "glob", "")
    ignore_case = Map.get(args, "ignore_case", false)
    limit = Map.get(args, "limit", 100)

    with :ok <- string(path, "path"),
         :ok <- string(glob, "glob"),
         :ok <- flag(ignore_case, "ignore_case"),
         :ok <- whole_number(limit, 1, 1_000, "limit"),
         fields = %{
           "pattern" => pattern,
           "path" => path,
           "glob" => glob,
           "ignore_case" => ignore_case,
           "max_matches" => limit
         },
         {:ok, result} <- request(opts, "search", fields) do
      {:ok,
       %{
         "files" => Enum.map(result["files"], &matched/1),
         "truncated" => result["truncated"],
         "skipped" => result["skipped"]
       }}
    end
  end

  def search(_args, _opts), do: refused("search")

  defp matched(file) do
    numbered =
      Enum.map(file["matches"], fn %{"line" => number, "text" => text, "cut" => cut} ->
        {number, text, not cut}
      end)

    %{
      "path" => Shown.normalize(file["path"]),
      "tag" => tag(file["hash"]),
      "hash" => file["hash"],
      "total_lines" => file["total_lines"],
      "content" => listing(numbered),
      "shown" => runs(numbered)
    }
  end

  @doc "Writes a whole file: a new one, or one whose every line the model has been shown."
  def write(%{"path" => path, "content" => new}, versions, opts)
      when is_binary(path) and is_binary(new) do
    with :ok <- outside_git(path),
         :ok <- fits(new) do
      case request(opts, "stat", %{"path" => path}) do
        {:error, "not_found: " <> _} -> put(opts, path, new, "absent")
        {:ok, _there} -> write_over(opts, path, new, versions)
        error -> error
      end
    end
  end

  def write(_args, _versions, _opts), do: refused("write")

  defp write_over(opts, path, new, versions) do
    # One line at most: the hash and the number of lines are of the whole file.
    fields = %{"from_line" => 1, "max_lines" => 1, "limit" => 1}

    with {:ok, _data, result} <- fetch(opts, path, fields),
         {:ok, version} <- version(versions, result["hash"]),
         :ok <- seen_whole(opts, result["total_lines"], version) do
      put(opts, path, new, result["hash"])
    end
  end

  defp seen_whole(_opts, 0, _version), do: :ok

  defp seen_whole(opts, total, version) do
    case EditCheck.check(core(opts), total, spans(version), [{0, total}]) do
      :ok ->
        :ok

      {:refused, {"unseen_lines", _part, line}} ->
        {:error,
         "you were shown only part of this file (not line #{line + 1}); " <>
           "read all of it before writing over it, or use edit. A line that is cut is never " <>
           "shown whole"}

      other ->
        unchecked(other)
    end
  end

  # What was written is the model's own, so all of its lines are known to it. Every change to a
  # file goes through here.
  defp put(opts, path, data, expected) do
    fields = %{"path" => path, "data_b64" => Base.encode64(data), "expect_hash" => expected}

    with :ok <- outside_git(path),
         :ok <- no_link(opts, path),
         {:ok, %{"hash" => hash}} <- request(opts, "write", fields) do
      total = length(Text.lines(data))

      {:ok,
       %{
         "path" => Shown.normalize(path),
         "tag" => tag(hash),
         "hash" => hash,
         "total_lines" => total,
         "shown" => if(total > 0, do: [[1, total]], else: [])
       }}
    end
  end

  @doc "Changes lines by number (`tag` and `edits`), or one piece of text (`old` and `new`)."
  def edit(%{"path" => path, "tag" => tag, "edits" => edits}, versions, opts)
      when is_binary(path) and is_binary(tag) do
    with {:ok, parts} <- parts(edits),
         {:ok, version} <- tagged(versions, tag),
         {:ok, data, result} <- whole(opts, path),
         :ok <- unchanged(result["hash"], version.hash) do
      text = Text.split(data)
      spans = Enum.map(parts, fn {first, last, _lines} -> {first, last} end)

      case EditCheck.check(core(opts), length(text.lines), spans(version), spans) do
        :ok ->
          {edited, changed} = Text.splice(text, parts)
          save(opts, path, Text.join(edited), result["hash"], changed)

        {:refused, refusal} ->
          {:error, why(refusal, length(text.lines))}

        other ->
          unchecked(other)
      end
    end
  end

  def edit(%{"path" => path, "old" => "", "new" => new}, _versions, opts)
      when is_binary(path) and is_binary(new) do
    with :ok <- fits(new), do: put(opts, path, new, "absent")
  end

  def edit(%{"path" => path, "old" => old, "new" => new}, versions, opts)
      when is_binary(path) and is_binary(old) and is_binary(new) do
    with :ok <- any(versions),
         {:ok, data, result} <- whole(opts, path),
         {:ok, version} <- version(versions, result["hash"]),
         {:ok, first, last, edited, added} <- replace(data, old, new) do
      total = length(Text.split(data).lines)

      case EditCheck.check(core(opts), total, spans(version), [{first, last}]) do
        :ok ->
          save(opts, path, edited, result["hash"], [{first, added}])

        {:refused, {"unseen_lines", _part, line}} ->
          {:error, "line #{line + 1} was not shown to you; read it before editing it"}

        other ->
          unchecked(other)
      end
    end
  end

  def edit(_args, _versions, _opts),
    do: {:error, "edit takes a path, and either tag and edits or old and new"}

  # The lines that the text `old` covers, the new content, and how many lines took their place.
  defp replace(data, old, new) do
    case :binary.match(data, old) do
      :nomatch -> replace_lines(data, old, new)
      {at, length} -> replace_bytes(data, old, new, at, length)
    end
  end

  defp replace_bytes(data, old, new, at, length) do
    # From one byte on, so that a second match that overlaps the first is seen.
    rest = [scope: {at + 1, byte_size(data) - at - 1}]

    if :binary.match(data, old, rest) == :nomatch do
      before = binary_part(data, 0, at)
      after_old = binary_part(data, at + length, byte_size(data) - at - length)
      first = newlines(before)
      new = ended_as(data, first, new)
      start = before <> new
      # A line end that goes, with text left before it, joins the line after it to the change.
      joins =
        String.ends_with?(old, "\n") and after_old != "" and start != "" and
          not String.ends_with?(start, "\n")

      covered = newlines(binary_part(old, 0, length - 1)) + 1
      last = first + covered + if(joins, do: 1, else: 0)
      added = max(length(Text.lines(new)), 1) + if(joins, do: 1, else: 0)
      {:ok, first, last, start <> after_old, added}
    else
      {:error, "old is in the file more than once"}
    end
  end

  # New text takes the line ends of the line that it goes into.
  defp ended_as(data, line, new) do
    case Enum.at(Text.split(data).lines, line) do
      {_content, "\r\n"} ->
        new |> String.replace("\r\n", "\n") |> String.replace("\n", "\r\n")

      _other ->
        new
    end
  end

  # Forgiving: the same lines, whatever the white space at their ends or one shift of indentation.
  defp replace_lines(data, old, new) do
    text = Text.split(data)

    case Text.find(Enum.map(text.lines, &elem(&1, 0)), old) do
      {:ok, at, count, fit} ->
        with {:ok, lines} <- fitted(Text.lines(new), fit) do
          {edited, [{_first, added}]} = Text.splice(text, [{at, at + count, lines}])
          {:ok, at, at + count, Text.join(edited), added}
        end

      {:error, :ambiguous} ->
        {:error, "old is in the file more than once"}

      {:error, :not_found} ->
        {:error, "old is not in the file"}

      {:error, :too_costly} ->
        {:error,
         "old is made of lines that are in too many places to look for; edit these lines by " <>
           "number, or give old with a line that is rarer"}
    end
  end

  defp fitted(lines, fit) do
    Enum.reduce_while(Enum.reverse(lines), {:ok, []}, fn line, {:ok, done} ->
      case fit.(String.replace_suffix(line, "\r", "")) do
        {:ok, line} -> {:cont, {:ok, [line | done]}}
        :error -> {:halt, {:error, "new is indented less than the lines that old matched"}}
      end
    end)
  end

  defp newlines(data), do: length(:binary.matches(data, "\n"))

  # The parts of an edit as spans counted from 0, each with its new lines, in the file's order.
  defp parts(edits) when is_list(edits) and length(edits) in 1..@parts do
    Enum.reduce_while(edits, {:ok, []}, fn edit, {:ok, parts} ->
      case part(edit) do
        {:ok, part} -> {:cont, {:ok, [part | parts]}}
        :error -> {:halt, {:error, part_shape()}}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, Enum.sort_by(parts, fn {first, last, _lines} -> {first, last} end)}
      error -> error
    end
  end

  defp parts(_edits), do: {:error, "edits is a list of 1 to #{@parts} changes"}

  defp part(%{"from" => from, "to" => to, "lines" => lines} = edit)
       when map_size(edit) == 3 and is_integer(from) and is_integer(to) and from >= 1 and
              to >= from do
    with :ok <- new_lines(lines), do: {:ok, {from - 1, to, lines}}
  end

  defp part(%{"after" => line, "lines" => [_ | _] = lines} = edit)
       when map_size(edit) == 2 and is_integer(line) and line >= 0 do
    with :ok <- new_lines(lines), do: {:ok, {line, line, lines}}
  end

  defp part(_edit), do: :error

  defp new_lines(lines) when is_list(lines) do
    if Enum.all?(lines, &(is_binary(&1) and not String.contains?(&1, "\n"))),
      do: :ok,
      else: :error
  end

  defp new_lines(_lines), do: :error

  defp part_shape,
    do:
      ~s(each change is {"from", "to", "lines"} to replace lines, ) <>
        ~s(or {"after", "lines"} to add them; lines is a list of lines without newlines)

  # Writes the new content and shows the lines around each change with their new numbers.
  defp save(opts, path, data, expected, changed) do
    with :ok <- fits(data),
         {:ok, written} <- put(opts, path, data, expected) do
      lines = data |> Text.split() |> Map.fetch!(:lines) |> Enum.map(&elem(&1, 0))
      total = length(lines)

      numbers =
        changed
        |> Enum.map(fn {first, count} ->
          {max(first + 1 - @around, 1), min(first + count + @around, total)}
        end)
        |> Enum.filter(fn {first, last} -> first <= last end)
        |> Shown.merge()
        |> Enum.flat_map(fn {first, last} -> Enum.to_list(first..last) end)
        |> Enum.take(@snippet_lines)

      numbered = pick(lines, numbers)

      {:ok,
       Map.merge(written, %{
         "total_lines" => total,
         "content" => listing(numbered),
         "shown" => runs(numbered)
       })}
    end
  end

  # The lines with the numbers asked for, which are in order.
  defp pick(lines, numbers) do
    {picked, _rest, _at} =
      Enum.reduce(numbers, {[], lines, 1}, fn number, {picked, rest, at} ->
        [line | rest] = Enum.drop(rest, number - at)
        {text, whole} = Text.show(line)
        {[{number, text, whole} | picked], rest, number + 1}
      end)

    Enum.reverse(picked)
  end

  defp listing(numbered),
    do: Enum.map_join(numbered, fn {number, text, _whole} -> "#{number}:#{text}\n" end)

  # The runs of the lines that are shown whole.
  defp runs(numbered) do
    ranges = for {number, _text, true} <- numbered, do: {number, number}
    Enum.map(Shown.merge(ranges), fn {first, last} -> [first, last] end)
  end

  defp spans(%{ranges: ranges}), do: Enum.map(ranges, fn {first, last} -> {first - 1, last} end)

  defp tag(hash), do: binary_part(hash, 0, @tag_size)

  defp tagged(versions, tag) do
    case versions do
      %{^tag => version} ->
        {:ok, version}

      _none ->
        {:error, "you were not shown a version of this file with that tag; read it again"}
    end
  end

  defp version(versions, hash) do
    case Map.get(versions, tag(hash)) do
      %{hash: ^hash} = version -> {:ok, version}
      _none when map_size(versions) == 0 -> {:error, "read the file before changing it"}
      _other -> {:error, "the file has changed since it was read; read it again"}
    end
  end

  defp any(versions) when map_size(versions) == 0,
    do: {:error, "read the file before changing it"}

  defp any(_versions), do: :ok

  defp unchanged(hash, hash), do: :ok

  defp unchanged(_now, _then),
    do: {:error, "the file has changed since it was read; read it again"}

  defp why({"unseen_lines", _part, line}, _total),
    do: "line #{line + 1} was not shown to you; read it before editing it"

  defp why({"out_of_range", _part, _line}, total), do: "the file has #{total} lines"
  defp why({"overlap", _part, line}, _total), do: "two changes overlap at line #{line + 1}"
  defp why({reason, _part, _line}, _total), do: "the edit was refused: #{reason}"

  defp unchecked(_failure), do: {:error, "the edit could not be checked, so nothing was changed"}

  defp whole(opts, path) do
    # Checked before the file is read, not only at the write in `put/4`: an
    # edit of `.git/...` is refused however it is spelled, before any read.
    with :ok <- outside_git(path),
         {:ok, data, result} <- fetch(opts, path, %{"limit" => @edit_bytes}),
         true <- result["eof"] || {:error, "the file is too large to edit"},
         :ok <- readable(data, false) do
      {:ok, data, result}
    end
  end

  defp fetch(opts, path, fields) do
    case request(opts, "read", Map.put(fields, "path", path)) do
      {:ok, %{"data_b64" => data} = result} ->
        case Base.decode64(data) do
          {:ok, data} -> {:ok, data, result}
          :error -> {:error, "internal: an answer that cannot be read"}
        end

      error ->
        error
    end
  end

  # A component that is a link is not written through: `link -> .git` would
  # otherwise reach `.git` under a name the spelling check above passes.
  # Only a stat that says `link` blocks; anything else (absent, unreadable)
  # is left for the write itself to refuse.
  # Checked on the same decoded spelling `outside_git/1` uses, so a component
  # reached only through that spelling is the prefix stat'ed here. The guest
  # repeats this at write time, where no round-trip separates check and write.
  defp no_link(opts, path) do
    case decoded_for_check(path) do
      {:ok, decoded_path} ->
        # Stat every spelling the write could take: the decoded one (a component
        # only that spelling reaches) and the original one the guest is given.
        prefixes =
          [decoded_path, path]
          |> Enum.flat_map(fn spelling ->
            spelling
            |> Shown.normalize()
            |> String.split("/")
            |> Enum.scan("", fn name, seen ->
              if seen == "", do: name, else: seen <> "/" <> name
            end)
          end)
          |> Enum.uniq()

        if Enum.any?(prefixes, fn prefix ->
             match?({:ok, %{"kind" => "link"}}, request(opts, "stat", %{"path" => prefix}))
           end),
           do: {:error, "the path is a link: write what it names"},
           else: :ok

      :error ->
        {:error, "the path could not be checked, so nothing was written"}
    end
  end

  # Git runs what its directory names (hooks, `core.fsmonitor`) under the approval of an ordinary
  # `git` command. The case of a name does not matter to some file systems.
  # Fail closed: decode the whole path until it stops changing, and refuse if it has not
  # settled after many rounds or holds a NUL. A bounded 3 rounds let a separator or the
  # dot of `.git` encoded more times than that through, to be decoded again downstream.
  defp outside_git(path) do
    case decoded_for_check(path) do
      {:ok, decoded_path} ->
        names =
          decoded_path
          |> String.split("/")
          |> Enum.map(&git_name/1)

        if Enum.any?(names, &(&1 == ".git")),
          do: {:error, "nothing under .git is written or edited"},
          else: :ok

      :error ->
        {:error, "the path could not be checked, so nothing was written"}
    end
  rescue
    error ->
      Logger.error("the path could not be checked for .git: #{inspect(error)}")
      {:error, "the path could not be checked, so nothing was written"}
  end

  # Some file systems fold case and drop trailing dots and spaces, and a separator may be
  # spelled `\` or percent-encoded: what they would take for `.git` is refused here. What
  # precedes a `:` names the file on a stream-spelling system (`a/.git:stream` is `.git`).
  defp git_name(name) do
    name
    |> decoded()
    |> String.normalize(:nfkc)
    |> String.split(":", parts: 2)
    |> hd()
    |> then(&Regex.replace(~r/[ \t.]+$/, &1, ""))
    |> String.downcase(:ascii)
  end

  # The one decoded spelling both checks share: percent-decoded until settled,
  # NFKC-folded, with every separator spelling folded to `/`.
  defp decoded_for_check(path) do
    case fully_decoded(path) do
      {:ok, decoded_path} ->
        {:ok,
         decoded_path
         |> String.normalize(:nfkc)
         |> String.replace(["\\", "／", "＼", "∕", "⁄", "╲", "⧵"], "/")}

      :error ->
        :error
    end
  end

  defp fully_decoded(path), do: fully_decoded(path, 16)

  defp fully_decoded(path, 0) do
    if decoded(path) != path or String.contains?(path, <<0>>), do: :error, else: {:ok, path}
  end

  defp fully_decoded(path, left) do
    replaced = decoded(path)

    cond do
      String.contains?(replaced, <<0>>) -> :error
      replaced == path -> {:ok, path}
      true -> fully_decoded(replaced, left - 1)
    end
  end

  defp decoded(path) do
    Regex.replace(~r/%([0-9a-fA-F]{2})/, path, fn _match, hex ->
      <<String.to_integer(hex, 16)>>
    end)
  end

  defp request(opts, op, fields) do
    case Guest.request(Keyword.fetch!(opts, :guest), op, fields) do
      {:ok, result} ->
        if answers?(op, fields, result),
          do: {:ok, result},
          else: {:error, "internal: an answer that cannot be read"}

      {:error, code, message} ->
        {:error, "#{code}: #{message}"}
    end
  end

  # A guest of another version may leave out what is read here.
  # Every field a caller of `read` reads unconditionally when `from_line` is given is
  # required then; without it only what `whole/2` reads (`hash`, `eof`) and `size` if
  # present must be sound.
  defp answers?("read", fields, %{"data_b64" => data, "hash" => hash, "eof" => eof} = result),
    do:
      is_binary(data) and hash?(hash) and is_boolean(eof) and
        (not is_map_key(result, "size") or is_integer(result["size"])) and
        (not is_map_key(result, "cut") or is_boolean(result["cut"])) and
        (not is_map_key(fields, "from_line") or window?(result))

  defp answers?("stat", _fields, %{"kind" => kind, "size" => size} = result),
    do:
      kind in ["file", "directory", "link", "other"] and is_integer(size) and
        (not is_map_key(result, "mode") or is_integer(result["mode"]))
  defp answers?("write", _fields, %{"hash" => hash}), do: hash?(hash)

  defp answers?("list", _fields, %{"entries" => entries, "truncated" => truncated}),
    do: is_list(entries) and Enum.all?(entries, &is_map/1) and is_boolean(truncated)

  defp answers?("search", _fields, %{"files" => files, "truncated" => cut, "skipped" => skipped}),
    do: is_list(files) and Enum.all?(files, &file?/1) and is_boolean(cut) and is_integer(skipped)

  # An op this layer does not name is read as the map the guest answered; the ops
  # above keep requiring every field their callers read unconditionally.
  defp answers?(_op, _fields, result), do: is_map(result)

  defp window?(%{"total_lines" => total} = result),
    do: is_integer(total) and (not is_map_key(result, "cut") or is_boolean(result["cut"]))

  defp window?(_result), do: false

  defp file?(%{"path" => path, "hash" => hash, "total_lines" => total, "matches" => matches}),
    do:
      is_binary(path) and hash?(hash) and is_integer(total) and is_list(matches) and
        Enum.all?(matches, &line_match?/1)

  defp file?(_file), do: false

  defp line_match?(%{"line" => line, "text" => text, "cut" => cut}),
    do: is_integer(line) and line >= 1 and is_binary(text) and is_boolean(cut)
  defp line_match?(_match), do: false

  defp hash?(hash), do: is_binary(hash) and byte_size(hash) >= @tag_size

  defp core(opts), do: Keyword.fetch!(opts, :core)

  defp readable(data, cut) do
    if Text.text?(data, cut) and not String.contains?(data, <<0>>),
      do: :ok,
      else: {:error, "the file is not text"}
  end

  defp fits(data) when byte_size(data) <= @write_bytes, do: :ok
  defp fits(_data), do: {:error, "the content is too large"}

  defp whole_number(value, low, high, _name)
       when is_integer(value) and value >= low and value <= high,
       do: :ok

  defp whole_number(_value, low, high, name),
    do: {:error, "#{name} is a whole number from #{low} to #{high}"}

  defp string(value, _name) when is_binary(value), do: :ok
  defp string(_value, name), do: {:error, "#{name} is a text"}

  defp flag(value, _name) when is_boolean(value), do: :ok
  defp flag(_value, name), do: {:error, "#{name} is true or false"}

  defp refused(name), do: {:error, "the arguments of #{name} are not as it takes them"}
end
