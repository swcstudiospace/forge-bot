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
      Guest.stream(guest(opts), "exec", fields, nothing(), collect(emit),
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
        Map.put(nothing(), "cut", %{"stdout" => "", "stderr" => ""}),
        live(emit),
        [timeout: timeout + @answer_margin_ms] ++ extra
      )

    case answer do
      {:ok, state} ->
        running = state["state"] == "running" or state["more"]
        # With no look to come, what was held of a cut character is passed on as it is.
        unless running,
          do: for({name, held} <- output["cut"], held != "", do: emit.({name, held}))

        {stdout, stdout_next} = chunk(output["stdout"], state["stdout_next"], running)
        {stderr, stderr_next} = chunk(output["stderr"], state["stderr_next"], running)

        content = %{
          "job" => job,
          "state" => state["state"],
          "stdout" => stdout,
          "stderr" => stderr,
          "stdout_next" => stdout_next,
          "stderr_next" => stderr_next,
          "more" => state["more"],
          "lost_bytes" => state["stdout_lost"] + state["stderr_lost"]
        }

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

  # Text up to the last whole character, and where the next look starts. A character that the end
  # of a piece cuts is left for that look, while there is one to come.
  defp chunk(pieces, next, running) do
    data = IO.iodata_to_binary(pieces)
    held = if running, do: cut_bytes(data), else: 0
    whole = binary_part(data, 0, byte_size(data) - held)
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

  # As `collect/1`, for a job. A character that a piece cuts is not passed on until the rest of it
  # comes: the next look reads it again, so a half that was passed on would be seen twice.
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

  defp nothing, do: %{"stdout" => [], "stderr" => []}

  defp collect(emit) do
    fn name, data, output ->
      emit.({name, data})
      Map.update!(output, name, &[&1, data])
    end
  end

  # What a command wrote need not be text, and a result has to be.
  defp readable(chunks), do: chunks |> IO.iodata_to_binary() |> String.replace_invalid()

  defp argv(command), do: ["/bin/sh", "-c", command]

  defp request(opts, op, fields) do
    case Guest.request(guest(opts), op, fields) do
      {:ok, result} -> {:ok, result}
      {:error, code, message} -> {:error, "#{code}: #{message}"}
    end
  end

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
