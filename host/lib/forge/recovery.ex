# Origin: forge
defmodule Forge.Recovery do
  @moduledoc """
  At boot, takes up the sessions that were interrupted (SPEC section 8.2).

  Only a journal that shows unfinished work, recently enough, starts its session. One that cannot
  be read, or that does not add up to a session, starts nothing and does not keep the others from
  starting. Sessions are started one at a time with a pause between them.
  """

  use Task, restart: :transient

  alias Forge.{Host, Journal, Projection}

  require Logger

  def start_link(config), do: Task.start_link(__MODULE__, :run, [config])

  @doc false
  def run(config) do
    now = System.os_time(:millisecond)

    for session <- Enum.sort(File.ls!(config.root)), interrupted?(config, session, now) do
      {:ok, _warden} = Host.ensure(config, session)
      Process.sleep(config.recover_every_ms)
    end

    :ok
  end

  defp interrupted?(config, session, now) do
    dir = Path.join(config.root, session)

    File.exists?(Journal.path(dir)) and recent_work?(config, dir, now)
  rescue
    # Whole frames that hold what no session writes.
    error -> refuse(session, Exception.message(error))
  end

  defp recent_work?(config, dir, now) do
    case Journal.read(dir) do
      {:ok, commits} ->
        state = Projection.build(commits)
        Projection.pending?(state) and now - state.updated_at <= config.recover_within_ms

      {:error, reason} ->
        refuse(Path.basename(dir), inspect(reason))
    end
  end

  defp refuse(session, reason) do
    Logger.warning("session #{session} is not taken up: its journal is #{reason}")
    false
  end
end
