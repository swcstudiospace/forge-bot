# Origin: forge
defmodule Forge.Executor.Guest do
  @moduledoc """
  The coding tools, run in a `Forge.Guest`: `read`, `list`, `search`, `edit`, `write`, `shell`,
  `job_start`, `job_poll`, `job_wait` and `job_kill`. Its options are `guest`, the server, and
  `core`, the command that runs the core (`Forge.Core.command/1`), which decides edits.

  A command's output is passed on as it arrives, as `{name, data}` with `stdout` or `stderr`.
  """

  @behaviour Forge.Executor

  alias Forge.Executor.Guest.{Commands, Declarations, Files, Shown}

  @doc "The declarations of these tools (`Forge.Executor.Guest.Declarations.all/1`)."
  @spec tools(keyword()) :: [map()]
  def tools(opts \\ []), do: Declarations.all(opts)

  # What a call needs from the context, taken in the session: what the model has been shown of the
  # file that it changes, and how far it has read the job that it asks about.
  @impl true
  def context(%{name: name, args: %{"path" => path}}, messages, _opts)
      when name in ["edit", "write"] and is_binary(path),
      do: Shown.versions(messages, path)

  def context(%{name: name, args: %{"job" => job}}, messages, _opts)
      when name in ["job_poll", "job_wait"] and is_binary(job),
      do: Shown.offsets(messages, job)

  def context(_call, _messages, _opts), do: nil

  @impl true
  def run(%{args: args}, _emit, _opts) when not is_map(args),
    do: {:error, "the arguments are not an object"}

  def run(%{name: "read", args: args}, _emit, opts), do: Files.read(args, opts)
  def run(%{name: "list", args: args}, _emit, opts), do: Files.list(args, opts)
  def run(%{name: "search", args: args}, _emit, opts), do: Files.search(args, opts)

  def run(%{name: "edit", args: args} = call, _emit, opts),
    do: Files.edit(args, shown(call), opts)

  def run(%{name: "write", args: args} = call, _emit, opts),
    do: Files.write(args, shown(call), opts)

  def run(%{name: "shell", args: args}, emit, opts), do: Commands.shell(args, emit, opts)

  def run(%{name: "job_start", args: args} = call, _emit, opts),
    do: Commands.job_start(args, owner(call), opts)

  def run(%{name: "job_poll", args: args} = call, emit, opts),
    do: Commands.job_poll(args, owner(call), offsets(call), emit, opts)

  def run(%{name: "job_wait", args: args, id: id} = call, emit, opts),
    do: Commands.job_wait(args, owner(call), id, offsets(call), emit, opts)

  def run(%{name: "job_kill", args: args} = call, _emit, opts),
    do: Commands.job_kill(args, owner(call), opts)

  def run(_call, _emit, _opts), do: {:error, "there is no such tool"}

  # Jobs are the session's that started them: one guest may serve many sessions.
  defp owner(call), do: Map.get(call, :session, "")

  defp shown(%{context: %{} = versions}), do: versions
  defp shown(_call), do: %{}

  defp offsets(%{context: %{stdout: _, stderr: _} = offsets}), do: offsets
  defp offsets(_call), do: %{stdout: 0, stderr: 0}
end
