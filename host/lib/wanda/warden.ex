# Origin: wanda
defmodule Wanda.Warden do
  @moduledoc """
  Keeps one session running (SPEC section 8.2).

  A session that dies is started again after a delay that doubles from the first to the last bound.
  The count that gives a session up is in its journal, so a restart of the host does not forget it
  and a session that was given up stays down. A session whose journal cannot be trusted is not
  started at all. Should the journal not take that a session was given up, as on a full disk, the
  session is `:crashed` and the warden keeps trying to write it.
  """

  use GenServer, restart: :temporary

  alias Wanda.Host.Config
  alias Wanda.{Journal, Lease, Session}

  require Logger

  # The time between two tries to journal that the session was given up is the longest delay of the
  # backoff, within these. Until one succeeds a restart of the host forgets it, and each try reads
  # the journal.
  @least_retry_ms 100
  @most_retry_ms 5_000

  @doc false
  def start_link({%Config{} = config, id}),
    do: GenServer.start_link(__MODULE__, {config, id}, name: name(config, id))

  @doc false
  def name(config, id), do: {:via, Registry, {config.registry, id}}

  @impl true
  def init({config, id}) do
    Process.flag(:trap_exit, true)

    # `unrecorded` is the timer of the next try to journal that the session was given up, and how
    # many commits the journal had then.
    state = %{config: config, id: id, session: nil, down: nil, attempts: 0, unrecorded: nil}
    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state), do: {:noreply, start(state)}

  @impl true
  def handle_call(:session, _from, %{down: nil, session: nil} = state),
    do: {:reply, {:error, :restarting}, state}

  def handle_call(:session, _from, %{down: nil, session: session} = state),
    do: {:reply, {:ok, session}, state}

  def handle_call(:session, _from, %{down: down} = state),
    do: {:reply, {:error, down}, state}

  # An operator's decision, and the only way back for a session that is down.
  def handle_call(:revive, _from, %{down: nil} = state), do: {:reply, :ok, state}

  def handle_call(:revive, _from, %{down: :gave_up} = state) do
    case record(state, &revived/1) do
      :ok -> {:reply, :ok, start(%{state | down: nil, attempts: 0})}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # Whatever kept it from starting may be gone. If not, it goes down again for the same reason.
  def handle_call(:revive, _from, state) do
    state = start(%{state | down: nil, attempts: 0, unrecorded: nil})

    case state.down do
      nil -> {:reply, :ok, state}
      down -> {:reply, {:error, down}, state}
    end
  end

  @impl true
  def handle_info(:start, %{session: nil, down: nil} = state), do: {:noreply, start(state)}

  # A revival since then has cleared `unrecorded`, and with it what this timer is for.
  def handle_info({:timeout, timer, :give_up}, %{unrecorded: {timer, seen}} = state),
    do: {:noreply, give_up(state, seen)}

  def handle_info({:stable, session}, %{session: session} = state),
    do: {:noreply, %{state | attempts: 0}}

  def handle_info({:EXIT, session, reason}, %{session: session} = state) do
    state = %{state | session: nil}

    case reason do
      clean when clean in [:normal, :shutdown] -> {:stop, :normal, state}
      _failure -> {:noreply, retry(state)}
    end
  end

  # A session that failed while starting is told of by `start_link`'s answer.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{session: nil}), do: :ok

  def terminate(_reason, %{session: session}) do
    GenServer.stop(session, :shutdown)
  catch
    :exit, _already_gone -> :ok
  end

  defp dir(state), do: Path.join(state.config.root, state.id)

  # Journals what `entries` makes of the commits that are there, if anything. The warden lives on,
  # so the lease is given up however this ends.
  defp record(state, entries) do
    dir = dir(state)

    with {:ok, lease} <- Lease.acquire(dir) do
      try do
        with {:ok, journal, commits} <- Journal.open(dir, lease) do
          result = write(journal, entries.(commits))
          Journal.close(journal)
          result
        end
      after
        Lease.release(lease)
      end
    end
  end

  defp write(_journal, []), do: :ok

  defp write(journal, entries) do
    with {:ok, _journal, _commit} <- Journal.commit(journal, entries), do: :ok
  end

  defp revived(_commits), do: [%{"kind" => "revived"}]

  # With more commits than were seen, the last try was written after all though it failed, or
  # another process has had the session since. What it did with it then stands.
  defp gave_up(commits, seen) do
    if seen == :unknown or length(commits) == seen,
      do: [%{"kind" => "gave_up"}],
      else: []
  end

  defp start(state) do
    case Session.start_link({state.config, state.id, self()}) do
      {:ok, session} ->
        %{state | session: session}

      {:error, reason} when reason in [:gave_up, :corrupt, :locked, :no_proc] ->
        %{state | down: reason}

      {:error, _reason} ->
        retry(state)
    end
  end

  defp give_up(state) do
    seen =
      case Journal.read(dir(state)) do
        {:ok, commits} -> length(commits)
        {:error, _reason} -> :unknown
      end

    give_up(state, seen)
  end

  # The session is down whatever comes of this. Until it is journalled, a restart of the host would
  # forget it, so it is tried until it succeeds. Only a damaged journal is left: no session starts
  # from that one either.
  defp give_up(state, seen) do
    case record(state, &gave_up(&1, seen)) do
      :ok ->
        %{state | down: :gave_up, unrecorded: nil}

      {:error, :corrupt} ->
        Logger.error("session #{state.id}: giving up was not journalled: the journal is damaged")
        %{state | down: :corrupt, unrecorded: nil}

      {:error, reason} ->
        Logger.error("session #{state.id}: giving up is not journalled yet: #{inspect(reason)}")
        {_first, last} = state.config.backoff
        within = last |> max(@least_retry_ms) |> min(@most_retry_ms)
        timer = :erlang.start_timer(within, self(), :give_up)
        %{state | down: :crashed, unrecorded: {timer, seen}}
    end
  end

  # A session that keeps dying while at rest never reaches the count in its journal, so there is
  # also a count here.
  defp retry(state) do
    attempts = state.attempts + 1

    if attempts > state.config.max_failures + 1 do
      give_up(%{state | attempts: attempts})
    else
      {first, last} = state.config.backoff
      delay = min(first * Integer.pow(2, attempts - 1), last)
      Process.send_after(self(), :start, delay)
      %{state | attempts: attempts}
    end
  end
end
