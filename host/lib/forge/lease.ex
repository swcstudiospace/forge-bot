# Origin: forge
defmodule Forge.Lease do
  @moduledoc """
  The writer lease of a session (SPEC sections 5.1 and 8.2).

  Each holder has an epoch, one higher than the last, and a file `lease.<epoch>` that names it. The
  file is made with a hard link, which fails if it exists, so two claimants cannot both get an
  epoch. A holder is superseded as soon as a higher epoch exists. A dead process is told from a
  live one by its process id together with its start time and the boot it ran in.
  """

  @enforce_keys [:dir, :epoch]
  defstruct [:dir, :epoch]

  @type t :: %__MODULE__{dir: Path.t(), epoch: pos_integer()}

  @doc "Takes the lease for the calling process, unless a live process holds it."
  @spec acquire(Path.t()) :: {:ok, t()} | {:error, :locked | term()}
  def acquire(dir) do
    with :ok <- File.mkdir_p(dir) do
      current = highest(dir)

      if current > 0 and not released?(dir, current) and alive?(holder(dir, current)) do
        {:error, :locked}
      else
        claim(dir, current + 1)
      end
    end
  end

  @doc "Whether the lease was not given up and no one has taken a later one."
  @spec held?(t()) :: boolean()
  def held?(%__MODULE__{dir: dir, epoch: epoch}) do
    File.exists?(file(dir, epoch)) and not released?(dir, epoch) and
      not File.exists?(file(dir, epoch + 1))
  end

  @doc "Gives the lease up. The file stays, so that the epoch is never used again."
  @spec release(t()) :: :ok
  def release(%__MODULE__{dir: dir, epoch: epoch}) do
    _ = File.write(released(dir, epoch), "")
    :ok
  end

  defp claim(dir, epoch) do
    draft = Path.join(dir, "lease.draft.#{System.pid()}.#{System.unique_integer([:positive])}")

    holder = %{
      "os_pid" => System.pid(),
      "started" => start_time(System.pid()),
      "boot" => boot_id(),
      "process" => List.to_string(:erlang.pid_to_list(self()))
    }

    with :ok <- File.write(draft, JSON.encode!(holder), [:sync]) do
      result = File.ln(draft, file(dir, epoch))
      _ = File.rm(draft)

      case result do
        :ok ->
          taken(dir, epoch)

        {:error, :eexist} ->
          {:error, :locked}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # A claimant that was slow may be given an epoch whose file was pruned. It is not the holder.
  defp taken(dir, epoch) do
    if highest(dir) == epoch do
      prune(dir, epoch)
      {:ok, %__MODULE__{dir: dir, epoch: epoch}}
    else
      _ = File.rm(file(dir, epoch))
      {:error, :locked}
    end
  end

  # The newest file is enough to number the next one.
  defp prune(dir, epoch) do
    for old <- epochs(dir), old < epoch - 1 do
      _ = File.rm(file(dir, old))
      _ = File.rm(released(dir, old))
    end

    :ok
  end

  defp released(dir, epoch), do: file(dir, epoch) <> ".released"
  defp released?(dir, epoch), do: File.exists?(released(dir, epoch))

  defp file(dir, epoch), do: Path.join(dir, "lease.#{epoch}")

  defp epochs(dir) do
    for "lease." <> number <- File.ls!(dir),
        {epoch, ""} <- [Integer.parse(number)],
        do: epoch
  end

  defp highest(dir), do: Enum.max(epochs(dir), fn -> 0 end)

  defp holder(dir, epoch) do
    with {:ok, bytes} <- File.read(file(dir, epoch)),
         {:ok, holder} <- JSON.decode(bytes) do
      holder
    else
      _unreadable -> %{}
    end
  end

  defp alive?(%{"os_pid" => os_pid, "started" => started, "boot" => boot, "process" => process})
       when is_binary(os_pid) and is_binary(process) do
    cond do
      boot != boot_id() or start_time(os_pid) != started -> false
      # This BEAM: the holder is one of its processes, which may have died since.
      os_pid == System.pid() -> process_alive?(process)
      true -> true
    end
  end

  defp alive?(_unreadable), do: false

  # A name that is no process of this node holds nothing.
  defp process_alive?(process) do
    Process.alive?(:erlang.list_to_pid(String.to_charlist(process)))
  rescue
    ArgumentError -> false
  end

  # The 22nd field of /proc/<pid>/stat, counted after the name, which may hold spaces.
  defp start_time(os_pid) do
    case File.read("/proc/#{os_pid}/stat") do
      {:ok, stat} ->
        stat |> String.split(")") |> List.last() |> String.split() |> Enum.at(19)

      {:error, _reason} ->
        nil
    end
  end

  defp boot_id do
    case File.read("/proc/sys/kernel/random/boot_id") do
      {:ok, id} -> String.trim(id)
      {:error, _reason} -> nil
    end
  end
end
