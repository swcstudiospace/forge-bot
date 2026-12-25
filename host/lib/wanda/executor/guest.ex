# Origin: wanda
defmodule Wanda.Executor.Guest do
  @moduledoc """
  The coding tools, run in a `Wanda.Guest`: `read`, `list`, `search`, `edit`, `write`, `shell`,
  `job_start`, `job_poll`, `job_wait` and `job_kill`. Its options are `guest`, the server, or
  `guests`, a `Wanda.Guests` that gives each session its own, and `core`, the command that runs the
  core (`Wanda.Core.command/1`), which decides edits.

  A command's output is passed on as it arrives, as `{name, data}` with `stdout` or `stderr`.
  """

  @behaviour Wanda.Executor

  alias Wanda.Executor.Guest.{Commands, Declarations, Files, Shown}

  @names ~w(read list search edit write shell job_start job_poll job_wait job_kill)

  @doc "The declarations of these tools (`Wanda.Executor.Guest.Declarations.all/1`)."
  @spec tools(keyword()) :: [map()]
  def tools(opts \\ []), do: Declarations.all(opts)

  # What a call needs from the context, taken in the session: what the model has been shown of the
  # file that it changes, and how far it has read the job that it asks about.
  @impl true
  def context(%{name: name, args: %{"path" => path}}, messages, _opts)
      when name in ["edit", "write"] and is_binary(path),
      do: Shown.versions(messages, path)

  def context(%{name: name, args: %{"job" => job}} = call, messages, _opts)
      when name in ["job_poll", "job_wait"] and is_binary(job),
      do: Shown.offsets(messages, job, Map.get(call, :id))

  def context(_call, _messages, _opts), do: nil

  @impl true
  def run(%{args: args}, _emit, _opts) when not is_map(args),
    do: {:error, "the arguments are not an object"}

  def run(%{name: name, args: _} = call, emit, opts) when name in @names do
    case placed(call, opts) do
      {:ok, opts} -> tool(call, emit, opts)
      {:error, message} -> {:error, message}
    end
  end

  def run(_call, _emit, _opts), do: {:error, "there is no such tool"}

  # The guest of the call's session. It is made when a tool first needs it.
  defp placed(call, opts) do
    with {:ok, guests} <- Keyword.fetch(opts, :guests),
         session when is_binary(session) and session != "" <- owner(call),
         {:ok, guest} <- Wanda.Guests.ensure(guests, session) do
      {:ok, Keyword.put(opts, :guest, guest)}
    else
      :error -> {:ok, opts}
      {:error, message} -> {:error, message}
      _no_session -> {:error, "a call without a session has no guest"}
    end
  end

  defp tool(%{name: "read", args: args}, _emit, opts), do: Files.read(args, opts)
  defp tool(%{name: "list", args: args}, _emit, opts), do: Files.list(args, opts)
  defp tool(%{name: "search", args: args}, _emit, opts), do: Files.search(args, opts)

  defp tool(%{name: "edit", args: args} = call, _emit, opts),
    do: Files.edit(args, shown(call), opts)

  defp tool(%{name: "write", args: args} = call, _emit, opts),
    do: Files.write(args, shown(call), opts)

  defp tool(%{name: "shell", args: args}, emit, opts), do: Commands.shell(args, emit, opts)

  defp tool(%{name: "job_start", args: args} = call, _emit, opts),
    do: Commands.job_start(args, owner(call), opts)

  defp tool(%{name: "job_poll", args: args} = call, emit, opts),
    do: Commands.job_poll(args, owner(call), offsets(call), emit, opts)

  defp tool(%{name: "job_wait", args: args, id: id} = call, emit, opts),
    do: Commands.job_wait(args, owner(call), id, offsets(call), emit, opts)

  defp tool(%{name: "job_kill", args: args} = call, _emit, opts),
    do: Commands.job_kill(args, owner(call), opts)

  # Jobs are the session's that started them: a guest given as `guest` may serve many sessions.
  defp owner(call), do: Map.get(call, :session, "")

  defp shown(%{context: %{} = versions}), do: versions
  defp shown(_call), do: %{}

  defp offsets(%{context: %{stdout: _, stderr: _} = offsets}), do: offsets
  defp offsets(_call), do: %{stdout: 0, stderr: 0}
end
