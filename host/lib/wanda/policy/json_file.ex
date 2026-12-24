# Origin: wanda
defmodule Wanda.Policy.JsonFile do
  @moduledoc """
  Rules kept in a file, such as `{"tools": {"shell": "allow", "write": "ask"}}`. Its option is the
  path, which must be absolute: a relative one would name another file from another working
  directory. A file that is missing, too large, of any other shape or with a name twice cannot be
  read, which denies every tool (`Wanda.Policy`).
  """

  @behaviour Wanda.Policy

  @max_bytes 65_536

  @impl true
  def rules(path) when not is_binary(path), do: {:error, :malformed}

  def rules(path) do
    with :absolute <- Path.type(path),
         {:ok, %File.Stat{type: :regular}} <- File.stat(path),
         {:ok, text} <- read(path),
         {:ok, %{"tools" => rules} = policy} when map_size(policy) == 1 <- decode(text) do
      {:ok, rules}
    else
      type when type in [:relative, :volumerelative] -> {:error, :relative_path}
      {:error, reason} -> {:error, reason}
      _other -> {:error, :malformed}
    end
  end

  # The cap holds for the bytes that are read: a file may grow after any look at its size.
  # The path is looked at again after the read, so a file replaced by something that is not
  # a regular file while it was read is not trusted. A replacement by a FIFO before the
  # open would still block it; `Wanda.Policy.read/1` bounds that with its task timeout
  # and denies every tool rather than hang the turn.
  defp read(path) do
    # Look before opening: opening a FIFO blocks until a writer comes, so a path that
    # is not a regular file is refused from its stat and never opened. A swap after
    # this look is still bounded by the caller's task timeout in `Wanda.Policy.read/1`.
    case File.stat(path) do
      {:ok, %File.Stat{type: type}} when type != :regular -> {:error, :malformed}
      _other -> read_open(path)
    end
  end

  defp read_open(path) do
    # `File.open/3` with a function gives back `{:ok, fun_result}` when the file
    # opens and `{:error, reason}` when it does not, so the reader's result is
    # unwrapped one level.
    reader = fn fd ->
      # Stat the open fd, not the path: a path re-stat after the read proves
      # nothing about the file that was read if it was swapped meanwhile.
      info = fd_info(fd)

      case IO.binread(fd, @max_bytes + 1) do
        text when is_binary(text) -> {:read, text, info}
        :eof -> {:read, "", info}
        other -> other
      end
    end

    case File.open(path, [:read, :binary], reader) do
      {:ok, {:read, text, _stat}} when byte_size(text) > @max_bytes -> {:error, :too_large}
      {:ok, {:read, text, :regular}} -> {:ok, text}
      {:ok, {:read, _text, _stat}} -> {:error, :malformed}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # The type of the file behind `fd`: element 3 of the `:file_info` record
  # (`size, type, ...`), `:other` when it cannot be told.
  defp fd_info(fd) do
    case :file.read_file_info(fd) do
      {:ok, info} -> elem(info, 2)
      _other -> :other
    end
  end

  # A later line that names a tool again must not be lost without a word.
  defp decode(text) do
    unique = [
      object_start: fn _outer -> %{} end,
      object_push: fn key, value, object ->
        if is_map_key(object, key), do: throw(:repeated), else: Map.put(object, key, value)
      end,
      object_finish: fn object, outer -> {object, outer} end
    ]

    case JSON.decode(text, nil, unique) do
      {policy, _acc, rest} -> if String.trim(rest) == "", do: {:ok, policy}, else: :error
      {:error, _reason} -> :error
    end
  catch
    :throw, :repeated -> :error
  end
end
