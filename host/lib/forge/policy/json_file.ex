# Origin: forge
defmodule Forge.Policy.JsonFile do
  @moduledoc """
  Rules kept in a file, such as `{"tools": {"shell": "allow", "write": "ask"}}`. Its option is the
  path. A file that is missing, too large, of any other shape or with a name twice cannot be read,
  which denies every tool (`Forge.Policy`).
  """

  @behaviour Forge.Policy

  @max_bytes 65_536

  @impl true
  def rules(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <- File.stat(path),
         {:ok, text} <- File.read(path),
         {:ok, %{"tools" => rules} = policy} when map_size(policy) == 1 <- decode(text) do
      {:ok, rules}
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :malformed}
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
