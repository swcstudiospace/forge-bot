# Origin: wanda
defmodule Wanda.EditCheck do
  @moduledoc """
  Asks the core whether an edit may be applied (docs/PROTOCOL.md, `edit.check`). A core is started
  for the one question: the answer depends on nothing but what is asked.

  Spans are `{start, end}` in lines counted from 0, the end left out. A part must lie in one run
  of shown lines, so only the run that holds each part's first line, or the line before an
  insertion, is sent: the question stays small however many runs there are.
  """

  alias Wanda.{CorePort, Envelope}

  @timeout 30_000
  # Each check starts a core of its own, under QEMU on some machines, and one reply may hold over
  # a hundred edits.
  @max_running 8
  # Time kept back from the slot wait so a reply already on its way is not
  # lost to a zero timeout when the slot was taken at the deadline.
  @grace_ms 1_000

  @type span :: {non_neg_integer(), non_neg_integer()}
  @type refusal :: {reason :: String.t(), edit :: non_neg_integer(), line :: non_neg_integer()}

  @doc "How many cores answer edit checks at one time on this node. Further checks wait."
  @spec max_running() :: pos_integer()
  def max_running, do: @max_running

  @spec check(Wanda.Core.command(), non_neg_integer(), [span()], [span()]) ::
          :ok | {:refused, refusal()} | {:error, term()}
  def check(command, lines, shown, edits) do
    # A holder takes no second slot: a nested check from a process already holding one
    # would otherwise take another (up to the bound) instead of failing at once.
    if Process.get({__MODULE__, :slot}) do
      {:error, :timeout}
    else
      deadline = System.monotonic_time(:millisecond) + @timeout

      case take_slot(deadline - @grace_ms, 1) do
        nil ->
          {:error, :timeout}

        lock ->
          Process.put({__MODULE__, :slot}, lock)

          try do
            # The slot wait and the core's answer share the one deadline.
            ask(command, lines, shown, edits, max(deadline - System.monotonic_time(:millisecond), 0))
          after
            Process.delete({__MODULE__, :slot})

            try do
              :global.del_lock(lock, [node()])
            catch
              :exit, _reason -> :ok
            end
          end
      end
    end
  end

  # A lock of `:global` is let go when its holder dies, so a check that is cancelled frees its
  # slot. A holder takes no second slot and waits no longer than `@timeout`, so none is stuck.
  defp take_slot(deadline, wait) do
    # Start at a different slot each round and sleep a jittered time, so contenders do
    # not all hammer slot 1 and the lock server in lockstep; a lock-server exit while
    # trying counts as busy, not as a crash of the caller.
    first = :rand.uniform(@max_running)
    slots = Enum.map(0..(@max_running - 1), fn offset -> rem(first + offset - 1, @max_running) + 1 end)

    free =
      Enum.find_value(slots, fn slot ->
        # One name per slot for every caller: a name holding the caller's pid would
        # never contend, so two callers could take the same slot at once.
        lock = {__MODULE__, slot}

        taken =
          try do
            # Sync first so a restarted lock server on another node has seen the lock
            # before this one claims it can be taken.
            :global.sync()
            :global.set_lock(lock, [node()], 0)
          catch
            :exit, _reason -> false
          end

        if taken, do: lock
      end)

    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      free -> free
      remaining <= 0 -> nil
      true ->
        Process.sleep(min(wait + :rand.uniform(10), remaining))
        take_slot(deadline, min(wait * 2, 50))
    end
  end

  defp ask({executable, args}, lines, shown, edits, within) do
    body = %{"lines" => lines, "shown" => pairs(needed(shown, edits)), "edits" => pairs(edits)}

    with {:ok, frame} <-
           Envelope.encode(%{seq: 0, type: "edit.check", run_id: "edit", body: body}),
         {:ok, port} <- CorePort.open(executable, args) do
      try do
        with :ok <- CorePort.send_frame(port, frame),
             {:ok, payload} <- CorePort.receive_frame(port, within),
             {:ok, answer} <- Envelope.decode(payload) do
          verdict(answer)
        end
      after
        CorePort.close(port)
      end
    end
  end

  defp needed(shown, edits) do
    edits
    |> Enum.map(fn
      {first, last} when first < last -> first
      {first, _last} -> max(first - 1, 0)
    end)
    |> Enum.map(fn line -> Enum.find(shown, fn {a, b} -> a <= line and line < b end) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp pairs(spans), do: Enum.map(spans, fn {first, last} -> [first, last] end)

  defp verdict(%{type: "edit.accepted"}), do: :ok

  defp verdict(%{type: "edit.refused", body: %{"reason" => why, "edit" => edit, "line" => line}}),
    do: {:refused, {why, edit, line}}

  defp verdict(_other), do: {:error, :unexpected_answer}
end
