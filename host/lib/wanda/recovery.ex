# Origin: wanda
defmodule Wanda.Recovery do
  @moduledoc """
  At boot, takes up the sessions that were interrupted (SPEC section 8.2).

  Only a journal that shows unfinished work, recently enough, starts its session. One that cannot
  be read, or that does not add up to a session, starts nothing and does not keep the others from
  starting, and neither does one that fails to start. Only a directory that is named as a session
  may be is looked at. Sessions are started one at a time with a pause between them.
  """

  use Task, restart: :transient

  alias Wanda.{Host, Journal, Projection}

  require Logger

  # The names that `Wanda.Host` accepts for a session.
  @id ~r/\A[A-Za-z0-9_-]{1,64}\z/

  def start_link(config), do: Task.start_link(__MODULE__, :run, [config])

  @doc false
  def run(config) do
    now = System.os_time(:millisecond)

    for session <- sessions(config.root), interrupted?(config, session, now) do
      start(config, session)
      Process.sleep(config.recover_every_ms || 0)
    end

    :ok
  end

  # A root that cannot be read must not take the host down with it.
  defp sessions(root) do
    case File.ls(root) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Regex.match?(@id, &1) and real_dir?(Path.join(root, &1))))
        |> Enum.sort()

      {:error, reason} ->
        Logger.error("no session is taken up: #{root} cannot be read: #{inspect(reason)}")
        []
    end
  end

  defp start(config, session) do
    case Host.ensure(config, session) do
      {:ok, _warden} ->
        :ok

      {:error, reason} ->
        Logger.warning("session #{session} is not taken up: it did not start: #{inspect(reason)}")
    end
  end

  # `lstat` does not follow links: a symlink named as a session is not one, and a journal
  # reached through a link is not read as this root's.
  defp real_dir?(path) do
    match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))
  end

  defp real_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp interrupted?(config, session, now) do
    dir = Path.join(config.root, session)
    journal = Journal.path(dir)

    cond do
      not real_dir?(dir) ->
        false

      # A journal that is there but is not a regular file cannot be read: say so,
      # as `recent_work?/3` does for one that fails to parse. A missing one is a
      # session that was never started, which is left alone in silence.
      not real_file?(journal) ->
        case File.lstat(journal) do
          {:ok, _stat} ->
            Logger.warning("session #{session} is not taken up: its journal is not a file")
            false

          {:error, :enoent} ->
            false

          {:error, reason} ->
            Logger.warning("session #{session} is not taken up: its journal is #{inspect(reason)}")
            false
        end

      true ->
        recent_work?(config, dir, now)
    end
  end

  defp recent_work?(config, dir, now) do
    with {:ok, commits} <- Journal.read(dir),
         {:ok, state} <- Projection.load(commits) do
      Projection.pending?(state) and now - state.updated_at <= config.recover_within_ms
    else
      {:error, reason} ->
        session = Path.basename(dir)
        Logger.warning("session #{session} is not taken up: its journal is #{inspect(reason)}")
        false
    end
  end
end
