# Origin: wanda
defmodule Wanda.Executor.Guest.Commands do
  @moduledoc "The `shell` tool and the job tools."

  alias Wanda.Guest

  # What one result holds of each stream. The whole of it goes to the model.
  @output_bytes 131_072
  @job_output_bytes 65_536
  @command_bytes 65_536
  @max_timeout_ms 600_000
  @default_timeout_ms 120_000
  @max_job_ms 86_400_000
  @default_job_ms 3_600_000
  @default_wait_ms 60_000
  # On top of a command's own time, for the answer to arrive.
  @answer_margin_ms 30_000

  def shell(%{"command" => command} = args, emit, opts)
      when is_binary(command) and byte_size(command) in 1..@command_bytes do
    timeout = Map.get(args, "timeout_ms", @default_timeout_ms)
    cwd = Map.get(args, "cwd", ".")

    with :ok <- milliseconds(timeout, 1, @max_timeout_ms),
         :ok <- directory(cwd) do
      run(command, cwd, timeout, emit, opts)
    end
  end

  def shell(_args, _emit, _opts), do: refused("shell")

  defp run(command, cwd, timeout, emit, opts) do
    fields = %{
      "argv" => argv(command),
      "cwd" => cwd,
      "timeout_ms" => timeout,
      "max_output_bytes" => @output_bytes
    }

    {answer, output} =
      Guest.stream(guest(opts), "exec", fields, nothing(), live(emit),
        timeout: timeout + @answer_margin_ms
      )

    # Nothing follows: what was held of a cut character is passed on as it is.
    flush(output, emit)
    stdout = readable(output["stdout"])
    stderr = readable(output["stderr"])

    case checked(answer, "exec") do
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

  def job_start(%{"command" => command} = args, owner, opts)
      when is_binary(command) and byte_size(command) in 1..@command_bytes do
    timeout = Map.get(args, "timeout_ms", @default_job_ms)
    cwd = Map.get(args, "cwd", ".")

    with :ok <- milliseconds(timeout, 1, @max_job_ms),
         :ok <- directory(cwd),
         fields = %{
           "argv" => argv(command),
           "cwd" => cwd,
           "timeout_ms" => timeout,
           "owner" => owner
         },
         {:ok, %{"job" => job}} <- request(opts, "job_start", fields) do
      {:ok, %{"job" => job}}
    end
  end

  def job_start(_args, _owner, _opts), do: refused("job_start")

  @doc "What the job has written since the model last looked, without waiting."
  def job_poll(%{"job" => job}, owner, offsets, emit, opts) when is_binary(job),
    do: output({job, owner}, offsets, 0, emit, opts, [])

  def job_poll(_args, _owner, _offsets, _emit, _opts), do: refused("job_poll")

  @doc """
  As `job_poll/5`, but waits for the job to end. A wait that runs out, or that steering interrupts,
  gives what there is and leaves the job running.
  """
  def job_wait(%{"job" => job} = args, owner, call_id, offsets, emit, opts)
      when is_binary(job) do
    timeout = Map.get(args, "timeout_ms", @default_wait_ms)

    with :ok <- milliseconds(timeout, 0, @max_timeout_ms) do
      output({job, owner}, offsets, timeout, emit, opts, interrupt: call_id)
    end
  end

  def job_wait(_args, _owner, _call_id, _offsets, _emit, _opts), do: refused("job_wait")

  defp output({job, owner}, offsets, timeout, emit, opts, extra) do
    # An earlier call of the reply gives the output; this one only says how the job stands.
    repeat = Map.get(offsets, :repeat, false)
    emit = if repeat, do: fn _output -> :ok end, else: emit

    fields = %{
      "job" => job,
      "owner" => owner,
      "stdout_from" => offsets.stdout,
      "stderr_from" => offsets.stderr,
      "timeout_ms" => timeout,
      "max_output_bytes" => @job_output_bytes
    }

    {answer, output} =
      Guest.stream(
        guest(opts),
        "job_wait",
        fields,
        nothing(),
        live(emit),
        [timeout: timeout + @answer_margin_ms] ++ extra
      )

    case checked(answer, "job_wait") do
      {:ok, state} ->
        content =
          if repeat,
            do: left_to_first(job, state),
            else: looked(job, state, output, emit, offsets)

        ended = Map.take(state, ["exit_code", "signal", "timed_out", "killed"])
        {:ok, Map.merge(content, ended)}

      # Interrupted before the guest took the wait up.
      {:error, "killed", _message} ->
        {:ok, %{"job" => job, "state" => "running", "stdout" => "", "stderr" => ""}}

      {:error, code, message} ->
        {:error, "#{code}: #{message}"}
    end
  end

  def job_kill(%{"job" => job}, owner, opts) when is_binary(job) do
    with {:ok, result} <- request(opts, "job_kill", %{"job" => job, "owner" => owner}) do
      ended = Map.take(result, ["ended_it", "exit_code", "signal", "timed_out", "killed"])
      {:ok, Map.put(ended, "job", job)}
    end
  end

  def job_kill(_args, _owner, _opts), do: refused("job_kill")

  defp looked(job, state, output, emit, offsets) do
    more = Map.get(state, "more", false)
    running = state["state"] == "running" or more
    # With no look to come, what was held of a cut character is passed on as it is.
    unless running, do: flush(output, emit)

    # An older guest gives no `*_next`: fall back to the raw bytes this look received.
    # `chunk/3` then backs off the bytes of a character it cut, which are part of those
    # raw bytes (`live/1` stores them and holds them in `cut` at the same time), so the
    # next look starts at the cut character, not past it and not inside it.
    stdout_next = Map.get(state, "stdout_next", raw_next(offsets.stdout, output, "stdout"))
    stderr_next = Map.get(state, "stderr_next", raw_next(offsets.stderr, output, "stderr"))

    {stdout, stdout_next} = chunk(output["stdout"], stdout_next, running)
    {stderr, stderr_next} = chunk(output["stderr"], stderr_next, running)

    %{
      "job" => job,
      "state" => state["state"],
      "stdout" => stdout,
      "stderr" => stderr,
      "stdout_next" => stdout_next,
      "stderr_next" => stderr_next,
      "more" => more,
      "lost_bytes" => Map.get(state, "stdout_lost", 0) + Map.get(state, "stderr_lost", 0)
    }
  end

  # Where the next look starts in the raw bytes: just past what this look received.
  # `chunk/3` backs off a cut character from there; the cut bytes are part of the raw
  # bytes, so counting them again here would count them twice.
  defp raw_next(from, output, name) do
    from + byte_size(IO.iodata_to_binary(output[name] || []))
  end

  # Without `stdout_next` and `stderr_next`, so that it does not move where the next look starts.
  defp left_to_first(job, state) do
    %{
      "job" => job,
      "state" => state["state"],
      "stdout" => "",
      "stderr" => "",
      "note" => "the output is left to the first call on this job in this reply"
    }
  end

  # Text up to the last whole character, and where the next look starts. A character that the end
  # of a piece cuts is left for that look, while there is one to come.
  defp chunk(pieces, next, running) do
    data = IO.iodata_to_binary(pieces)
    held = cut_bytes(data)
    whole = if running, do: binary_part(data, 0, byte_size(data) - held), else: data
    # The cut bytes never count as read, running or not: the next look starts at
    # them, so their completion is not skipped. A final held piece is flushed
    # live (invalid replaced, as here) instead of being given whole again.
    {String.replace_invalid(whole), next - held}
  end

  # How many bytes at the end are the start of a character that is not all there.
  defp cut_bytes(data) do
    size = byte_size(data)

    Enum.find(1..min(3, size)//1, 0, fn count ->
      tail = binary_part(data, size - count, count)
      match?({:incomplete, "", _rest}, :unicode.characters_to_binary(tail))
    end)
  end

  # Passes output on in whole characters: one that a piece cuts waits for the rest of it. A job's
  # next look reads it again, so a half that was passed on would be seen twice.
  defp live(emit) do
    fn name, data, output ->
      pending = output["cut"][name] <> data
      held = cut_bytes(pending)
      now = binary_part(pending, 0, byte_size(pending) - held)
      if now != "", do: emit.({name, now})

      output
      |> Map.update!(name, &[&1, data])
      |> put_in(["cut", name], binary_part(pending, byte_size(pending) - held, held))
    end
  end

  defp nothing do
    %{"stdout" => [], "stderr" => [], "cut" => %{"stdout" => "", "stderr" => ""}}
  end

  defp flush(output, emit) do
    for {name, held} <- output["cut"], held != "",
        do: emit.({name, String.replace_invalid(held)})
  end

  # What a command wrote need not be text, and a result has to be.
  defp readable(chunks), do: chunks |> IO.iodata_to_binary() |> String.replace_invalid()

  defp argv(command), do: ["/bin/sh", "-c", command]

  defp request(opts, op, fields) do
    case checked(Guest.request(guest(opts), op, fields), op) do
      {:ok, result} -> {:ok, result}
      {:error, code, message} -> {:error, "#{code}: #{message}"}
    end
  end

  # A guest of another version may leave out what is read here.
  defp checked({:ok, result}, op) do
    if answers?(op, result),
      do: {:ok, result},
      else: {:error, "internal", "an answer that cannot be read"}
  end

  defp checked(failure, _op), do: failure

  defp answers?("exec", %{
         "exit_code" => code,
         "timed_out" => timed_out,
         "killed" => killed,
         "stdout_truncated" => stdout,
         "stderr_truncated" => stderr
       }),
       do: is_integer(code) and Enum.all?([timed_out, killed, stdout, stderr], &is_boolean/1)

  # Counters and `more` are left out by older guests, above all of an exited job and of a
  # repeat look, which reads none of them: what is there must be sound, the rest defaults.
  defp answers?("job_wait", %{"state" => state} = result) when state in ["running", "exited"] do
    (not is_map_key(result, "more") or is_boolean(result["more"])) and
      Enum.all?(["stdout_next", "stderr_next", "stdout_lost", "stderr_lost"], fn key ->
        not is_map_key(result, key) or
          (is_integer(result[key]) and result[key] >= 0)
      end)
  end

  defp answers?("job_start", %{"job" => job}), do: is_binary(job)

  # The documented shape (docs/EXECUTOR.md): `ended_it`, and what `exec` gives. An older
  # or buggy guest answering `%{}` must not be taken for a job that ended.
  defp answers?("job_kill", %{"ended_it" => ended_it} = result) when is_boolean(ended_it) do
    (not is_map_key(result, "exit_code") or is_integer(result["exit_code"]) or
       is_nil(result["exit_code"])) and
      (not is_map_key(result, "signal") or is_integer(result["signal"]) or
         is_nil(result["signal"])) and
      Enum.all?(["timed_out", "killed"], fn key ->
        not is_map_key(result, key) or result[key] in [true, false, nil]
      end)
  end

  defp answers?("job_kill", _result), do: false
  # An op this layer does not name is read as the map the guest answered.
  defp answers?(_op, result), do: is_map(result)

  defp guest(opts), do: Keyword.fetch!(opts, :guest)

  defp milliseconds(value, low, high)
       when is_integer(value) and value >= low and value <= high,
       do: :ok

  defp milliseconds(_value, low, high),
    do: {:error, "timeout_ms is a whole number from #{low} to #{high}"}

  defp directory(cwd) when is_binary(cwd), do: :ok
  defp directory(_cwd), do: {:error, "cwd is a path"}

  defp refused(name), do: {:error, "the arguments of #{name} are not as it takes them"}
end
