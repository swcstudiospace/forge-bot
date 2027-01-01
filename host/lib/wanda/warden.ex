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

  # The least time between two tries to journal that the session was given up.
  @least_retry_ms 100

  @doc false
  def start_link({%Config{} = config, id}),
    do: GenServer.start_link(__MODULE__, {config, id}, name: name(config, id))

  @doc false
  def name(config, id), do: {:via, Registry, {config.registry, id}}

  @impl true
  def init({config, id}) do
    Process.flag(:trap_exit, true)

    # `unrecorded` is the timer of the next try to journal that the session was given up.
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
    case record(state, "revived") do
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
  def handle_info({:timeout, timer, :give_up}, %{unrecorded: timer} = state),
    do: {:noreply, give_up(%{state | unrecorded: nil})}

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

  # The warden lives on, so the lease is given up however this ends.
  defp record(state, kind) do
    dir = Path.join(state.config.root, state.id)

    with {:ok, lease} <- Lease.acquire(dir) do
      try do
        with {:ok, journal, _commits} <- Journal.open(dir, lease) do
          result = Journal.commit(journal, [%{"kind" => kind}])
          Journal.close(journal)

          case result do
            {:ok, _journal, _commit} -> :ok
            {:error, reason} -> {:error, reason}
          end
        end
      after
        Lease.release(lease)
      end
    end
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

  # The session is down whatever comes of this. Until it is journalled, a restart of the host would
  # forget it, so what may pass is tried again.
  defp give_up(state) do
    case record(state, "gave_up") do
      :ok ->
        %{state | down: :gave_up}

      # As when a session starts: the journal is damaged, or another process has the session.
      {:error, reason} when reason in [:corrupt, :locked, :no_proc] ->
        Logger.error("session #{state.id}: giving up was not journalled: #{inspect(reason)}")
        %{state | down: reason}

      {:error, reason} ->
        Logger.error("session #{state.id}: giving up is not journalled yet: #{inspect(reason)}")
        {_first, last} = state.config.backoff
        timer = :erlang.start_timer(max(last, @least_retry_ms), self(), :give_up)
        %{state | down: :crashed, unrecorded: timer}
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
