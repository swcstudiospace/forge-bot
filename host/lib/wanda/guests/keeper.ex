# Origin: wanda
defmodule Wanda.Guests.Keeper do
  @moduledoc false
  # One session's guest: finds or dispatches its job, holds the `Wanda.Guest` attached to it, and
  # ends it. It stops when the attachment ends; the next caller starts another.
  #
  # One keeper for a session is what keeps one attachment to its guest, since each attachment ends
  # the others. So one `Wanda.Guests` of one host drives a Nomad namespace.

  use GenServer, restart: :temporary

  alias Wanda.{Guest, Nomad}

  # The guest's own tree, the only one that is ever emptied. What the job mounts elsewhere for the
  # executor to work in is someone else's.
  @scratch "/alloc/data"
  @every 100
  @command_seconds "60"

  def start_link({name, config, key}),
    do: GenServer.start_link(__MODULE__, {config, key}, name: name)

  @impl true
  def init({config, key}) do
    Process.flag(:trap_exit, true)

    state = %{config: config, key: key, guest: nil, job: nil, allocation: nil, failure: nil}
    {:ok, state, {:continue, nil}}
  end

  # A keeper that is asked to discard what was never there makes no guest for it.
  @impl true
  def handle_continue(nil, %{config: config, key: key} = state) do
    case Nomad.jobs(config.nomad, key) do
      {:ok, jobs} -> {:noreply, %{state | failure: nil, allocation: {:found, jobs}}}
      {:error, message} -> {:noreply, %{state | failure: message}}
    end
  end

  @impl true
  def handle_call(_what, _from, %{failure: message} = state) when is_binary(message),
    do: {:stop, :normal, {:error, message}, state}

  def handle_call(:guest, _from, %{guest: nil} = state) do
    case attach(state) do
      {:ok, state} -> {:reply, {:ok, state.guest}, state}
      {:error, message} -> {:stop, :normal, {:error, message}, state}
    end
  end

  def handle_call(:guest, _from, %{guest: guest} = state) do
    if Process.alive?(guest),
      do: {:reply, {:ok, guest}, state},
      else: {:stop, :normal, :gone, state}
  end

  def handle_call(:discard, _from, %{guest: nil} = state), do: discard_unattached(state)

  def handle_call(:discard, _from, state), do: discard({:ok, state}, state)

  @impl true
  def handle_info({:EXIT, guest, _reason}, %{guest: guest} = state),
    do: {:stop, :normal, state}

  def handle_info({:EXIT, _other, :normal}, state), do: {:noreply, state}

  # The end of an attachment that failed to start is told here too, after its error.
  def handle_info({:EXIT, _other, _reason}, state), do: {:noreply, state}

  # No attachment is left behind by a keeper that goes: its caller would be given another.
  @impl true
  def terminate(_reason, %{guest: guest}), do: detach(guest)

  defp detach(nil), do: :ok

  # One that has ended already is detached. One that will not stop, stuck writing to its executor,
  # is killed.
  defp detach(guest) do
    GenServer.stop(guest, :normal, 5_000)
  catch
    :exit, {:timeout, _} -> Process.exit(guest, :kill)
    :exit, _gone -> :ok
  end

  # A guest is emptied and ended with no executor attached to it, so that one whose executor will
  # not answer can still be discarded.
  defp located(%{config: config} = state, job) do
    with {:ok, allocation} <- running(config.nomad, job, now() + config.wait),
         do: {:ok, %{state | job: job, allocation: allocation}}
  end

  defp discard({:ok, state}, _was),
    do: {:stop, :normal, end_guest(state), %{state | guest: nil}}

  defp discard({:error, message}, state), do: {:stop, :normal, {:error, message}, state}

  # An ended guest's tree goes when Nomad collects its job, so there is nothing to do for one that
  # has ended, or ends while it is being found.
  defp discard_unattached(%{config: config} = state) do
    with job when job != nil <- alive(config, state.allocation),
         {:error, _message} = error <- located(state, job),
         false <- ended?(config.nomad, job) do
      discard(error, state)
    else
      {:ok, _state} = found -> discard(found, state)
      _ended -> {:stop, :normal, :ok, state}
    end
  end

  defp attach(%{config: config, key: key} = state) do
    deadline = now() + config.wait

    with {:ok, job} <- job(state),
         {:ok, allocation} <- running(config.nomad, job, deadline),
         {:ok, guest} <- start(config, allocation) do
      {:ok, %{state | guest: guest, job: job, allocation: allocation}}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, _reason} -> {:error, "the executor of guest #{key} did not answer"}
    end
  end

  defp job(%{config: config, key: key, allocation: found}) do
    case alive(config, found) do
      nil ->
        once = key <> "." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        Nomad.dispatch(config.nomad, key, %{"session" => key, "kernel" => config.kernel}, once)

      job ->
        {:ok, job}
    end
  end

  # The newest job that still has, or waits for, a running allocation. One that cannot be asked
  # about counts, so that a session is not given a second guest.
  defp alive(config, {:found, jobs}) do
    Enum.find(jobs, fn job ->
      case Nomad.allocations(config.nomad, job) do
        {:ok, []} -> true
        {:ok, allocations} -> not Enum.all?(allocations, & &1.ended)
        {:error, _message} -> true
      end
    end)
  end

  defp running(nomad, job, deadline) do
    with {:ok, allocations} <- Nomad.allocations(nomad, job) do
      cond do
        found = Enum.find(allocations, & &1.running) ->
          {:ok, found.id}

        allocations != [] and Enum.all?(allocations, & &1.ended) ->
          {:error, "the guest ended as it started"}

        now() >= deadline ->
          {:error, "no guest started in time"}

        true ->
          Process.sleep(@every)
          running(nomad, job, deadline)
      end
    end
  end

  # `--sole` ends what an attachment that was lost may have left running.
  defp start(config, allocation) do
    Guest.start_link(
      executor: config.cli,
      args:
        command(config, allocation, ["-i"], ["--token-frame", "--sole", "--root", config.work]),
      env: Nomad.environment(config.nomad)
    )
  end

  defp command(config, allocation, input, flags) do
    ["alloc", "exec", "-namespace", config.nomad.namespace] ++
      input ++
      ["-t=false", "-e", "none", "-task", "guest", allocation, "wanda-executor"] ++ flags
  end

  # The executor ends first, so that nothing writes while the tree is emptied. The guest is then
  # ended from inside: stopping an allocation makes Nomad start a replacement, and stopping the job
  # takes a token that could also change what a guest is.
  defp end_guest(%{config: config, guest: guest, job: job} = state) do
    detach(guest)
    # A guest that has ended by itself needs nothing: Nomad removes its tree with its job.
    if ended?(config.nomad, job), do: :ok, else: empty_and_end(state)
  end

  defp empty_and_end(%{config: config, job: job, allocation: allocation}) do
    wiped = inside(config, allocation, ["--sole", "--wipe", "--root", @scratch])
    # Its first process goes and takes this command with it, so its own exit says nothing.
    _ = inside(config, allocation, ["--sole", "--end"])

    with :ok <- ended(config.nomad, job, now() + config.wait) do
      with :error <- wiped,
           do: {:error, "the guest has ended, but its work tree could not be emptied"}
    end
  end

  defp ended?(nomad, job) do
    case Nomad.allocations(nomad, job) do
      {:ok, [_ | _] = allocations} -> Enum.all?(allocations, & &1.ended)
      _unknown -> false
    end
  end

  # Nomad learns that the guest has ended a moment after it has. Until then the job would be taken
  # for the session's guest.
  defp ended(nomad, job, deadline) do
    with {:ok, allocations} <- Nomad.allocations(nomad, job) do
      cond do
        Enum.all?(allocations, & &1.ended) ->
          :ok

        now() >= deadline ->
          {:error, "the guest has not ended"}

        true ->
          Process.sleep(@every)
          ended(nomad, job, deadline)
      end
    end
  end

  # `timeout` kills a command that hangs: giving up on it from here would leave the program running.
  defp inside(config, allocation, flags) do
    args = command(config, allocation, ["-i=false"], flags)
    unset = for {name, _value} <- System.get_env(), do: {name, nil}
    env = unset ++ Nomad.environment(config.nomad)
    # Found here: the command has no PATH for `timeout` to search.
    cli = System.find_executable(config.cli) || config.cli
    bounded = ["--signal=KILL", @command_seconds, cli | args]

    case System.cmd("timeout", bounded, env: env, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      _failed -> :error
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
