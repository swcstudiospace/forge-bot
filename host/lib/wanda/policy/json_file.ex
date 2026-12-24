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
  defp read(path) do
    # `File.open/3` gives back what the reader returns: the text, `:eof` for an empty
    # file, or the reader's own `{:error, reason}` — and `{:error, reason}` itself when
    # the file cannot be opened at all.
    case File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)) do
      text when is_binary(text) and byte_size(text) > @max_bytes -> {:error, :too_large}
      text when is_binary(text) -> {:ok, text}
      :eof -> {:ok, ""}
      {:error, reason} -> {:error, reason}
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
