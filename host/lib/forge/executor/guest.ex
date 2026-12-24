# Origin: forge
defmodule Forge.Executor.Guest do
  @moduledoc """
  The tools `read`, `edit` and `shell`, run in a `Forge.Guest`. Its option is `guest`, the server.

  An edit replaces one exact piece of text, and is refused if the file changed since it was read.
  A shell command's output is passed on as it arrives, as `{name, data}` with `stdout` or `stderr`.
  """

  @behaviour Forge.Executor

  alias Forge.Guest

  # What one result holds. The whole of it goes to the model.
  @read_bytes 262_144
  @output_bytes 131_072
  @edit_bytes 1_048_576
  @command_bytes 65_536
  @max_timeout_ms 600_000
  @default_timeout_ms 120_000
  # On top of a command's own time, for the answer to arrive.
  @answer_margin_ms 30_000

  @doc """
  The declarations of these tools for the core. A command asks for approval unless `shell` says
  otherwise. An edit is allowed unless `edit` says otherwise: it stays in the work tree, but can
  change what a command that was approved goes on to do.
  """
  @spec tools(keyword()) :: [map()]
  def tools(opts \\ []) do
    [
      %{"name" => "read", "class" => "read", "decision" => "allow", "required" => ["path"]},
      %{
        "name" => "edit",
        "class" => "write",
        "decision" => Keyword.get(opts, :edit, "allow"),
        "required" => ["path", "old", "new"]
      },
      %{
        "name" => "shell",
        "class" => "execute",
        "decision" => Keyword.get(opts, :shell, "ask"),
        "required" => ["command"]
      }
    ]
  end

  @impl true
  def run(%{name: "read", args: %{"path" => path}}, _emit, opts) when is_binary(path) do
    with {:ok, data, result} <- fetch(opts, path, @read_bytes),
         {:ok, text} <- text(data, result["eof"]) do
      {:ok, %{"content" => text, "size" => result["size"], "truncated" => not result["eof"]}}
    end
  end

  def run(%{name: "edit", args: %{"path" => path, "old" => "", "new" => new}}, _emit, opts)
      when is_binary(path) and is_binary(new),
      do: put(opts, path, new, "absent")

  def run(%{name: "edit", args: %{"path" => path, "old" => old, "new" => new}}, _emit, opts)
      when is_binary(path) and is_binary(old) and is_binary(new) do
    with {:ok, data, result} <- fetch(opts, path, @edit_bytes),
         :ok <- whole(result),
         {:ok, edited} <- replace(data, old, new) do
      put(opts, path, edited, result["hash"])
    end
  end

  def run(%{name: "shell", args: %{"command" => command} = args}, emit, opts)
      when is_binary(command) and byte_size(command) in 1..@command_bytes do
    timeout = Map.get(args, "timeout_ms", @default_timeout_ms)
    cwd = Map.get(args, "cwd", ".")

    cond do
      not (is_integer(timeout) and timeout in 1..@max_timeout_ms) ->
        {:error, "timeout_ms is a whole number from 1 to #{@max_timeout_ms}"}

      not is_binary(cwd) ->
        {:error, "cwd is a path"}

      true ->
        shell(command, cwd, timeout, emit, opts)
    end
  end

  def run(%{name: name}, _emit, _opts) when name in ["read", "edit", "shell"],
    do: {:error, "the arguments of #{name} are not as it takes them"}

  def run(_call, _emit, _opts), do: {:error, "there is no such tool"}

  defp shell(command, cwd, timeout, emit, opts) do
    fields = %{
      "argv" => ["/bin/sh", "-c", command],
      "cwd" => cwd,
      "timeout_ms" => timeout,
      "max_output_bytes" => @output_bytes
    }

    collect = fn name, data, output ->
      emit.({name, data})
      Map.update!(output, name, &[&1, data])
    end

    {answer, output} =
      Guest.stream(
        Keyword.fetch!(opts, :guest),
        "exec",
        fields,
        %{"stdout" => [], "stderr" => []},
        collect,
        timeout: timeout + @answer_margin_ms
      )

    stdout = readable(output["stdout"])
    stderr = readable(output["stderr"])

    case answer do
      {:ok, result} ->
        content = %{
          "exit_code" => result["exit_code"],
          "stdout" => stdout,
          "stderr" => stderr,
          "timed_out" => result["timed_out"],
          "killed" => result["killed"],
          "truncated" => result["stdout_truncated"] or result["stderr_truncated"]
        }

        ended_well =
          result["exit_code"] == 0 and not result["timed_out"] and not result["killed"]

        if ended_well, do: {:ok, content}, else: {:error, content}

      {:error, code, message} ->
        {:error, %{"error" => "#{code}: #{message}", "stdout" => stdout, "stderr" => stderr}}
    end
  end

  # What a command wrote need not be text, and a result has to be.
  defp readable(chunks), do: chunks |> IO.iodata_to_binary() |> String.replace_invalid()

  defp fetch(opts, path, limit) do
    case request(opts, "read", %{"path" => path, "limit" => limit}) do
      {:ok, %{"data_b64" => data} = result} -> {:ok, Base.decode64!(data), result}
      error -> error
    end
  end

  defp put(opts, path, data, expected) do
    fields = %{"path" => path, "data_b64" => Base.encode64(data), "expect_hash" => expected}

    with {:ok, %{"size" => size}} <- request(opts, "write", fields) do
      {:ok, %{"path" => path, "size" => size}}
    end
  end

  defp request(opts, op, fields) do
    case Guest.request(Keyword.fetch!(opts, :guest), op, fields) do
      {:ok, result} -> {:ok, result}
      {:error, code, message} -> {:error, "#{code}: #{message}"}
    end
  end

  # A read that stops at its limit may stop inside a character.
  defp text(data, eof) do
    case :unicode.characters_to_binary(data) do
      text when is_binary(text) -> {:ok, text}
      {:incomplete, text, _rest} when not eof -> {:ok, text}
      _not_text -> {:error, "the file is not text"}
    end
  end

  defp whole(%{"eof" => true}), do: :ok
  defp whole(_result), do: {:error, "the file is too large to edit"}

  defp replace(data, old, new) do
    case :binary.match(data, old) do
      :nomatch ->
        {:error, "old is not in the file"}

      {at, length} ->
        # From one byte on, so that a second match that overlaps the first is seen.
        rest = [scope: {at + 1, byte_size(data) - at - 1}]

        if :binary.match(data, old, rest) == :nomatch do
          after_old = binary_part(data, at + length, byte_size(data) - at - length)
          {:ok, binary_part(data, 0, at) <> new <> after_old}
        else
          {:error, "old is in the file more than once"}
        end
    end
  end
end
