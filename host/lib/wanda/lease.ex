# Origin: wanda
defmodule Wanda.Lease do
  @moduledoc """
  The writer lease of a session (SPEC sections 5.1 and 8.2).

  Each holder has an epoch, one higher than the last, and a file `lease.<epoch>` that names it. The
  file is made with a hard link, which fails if it exists, so two claimants cannot both get an
  epoch. A holder is superseded as soon as a higher epoch exists. A dead process is told from a
  live one by its process id together with its start time and the boot it ran in. A process that
  dies without releasing the lease loses it for that reason alone.

  All of this is read from `/proc`, and a process id means something only in its own PID
  namespace. Every process that may claim a lease of a directory has to run on one Linux machine,
  in one PID namespace. A holder in another namespace would be taken for dead, and the lease taken
  from it. Without `/proc` no lease is given.
  """

  require Logger

  @enforce_keys [:dir, :epoch]
  defstruct [:dir, :epoch, :claim]

  # `claim` is what this holder wrote into its file, which no other holder writes.
  # It is not enforced, so a lease built by older code (without it) still works.
  @type t :: %__MODULE__{dir: Path.t(), epoch: pos_integer(), claim: binary() | nil}

  @doc "Takes the lease for the calling process, unless a live process holds it."
  @spec acquire(Path.t(), Path.t()) :: {:ok, t()} | {:error, :locked | :no_proc | term()}
  def acquire(dir, proc \\ "/proc") do
    with {:ok, self} <- identity(proc),
         :ok <- mkdir_durable(dir) do
      current = highest(dir)

      if current > 0 and not released?(dir, current) and
           alive?(holder(dir, current), proc, self["boot"]) do
        {:error, :locked}
      else
        claim(dir, current + 1, self)
      end
    end
  end

  @doc "Whether the lease was not given up and no one has taken a later one."
  @spec held?(t()) :: boolean()
  def held?(%__MODULE__{dir: dir, epoch: epoch, claim: claim}) when is_binary(claim) do
    File.read(file(dir, epoch)) == {:ok, claim} and
      highest(dir) == epoch and
      not released?(dir, epoch)
  end

  # A lease built without its claim (older code): held only if the file
  # names this very process, as it did before the claim was kept.
  def held?(%__MODULE__{dir: dir, epoch: epoch}) do
    holder = holder(dir, epoch)

    holder["process"] == List.to_string(:erlang.pid_to_list(self())) and
      highest(dir) == epoch and
      not released?(dir, epoch)
  end

  @doc "Gives the lease up. The file stays, so that the epoch is never used again."
  @spec release(t()) :: :ok
  def release(%__MODULE__{dir: dir, epoch: epoch}) do
    _ = File.write(released(dir, epoch), "")
    :ok
  end

  # A new directory is durable only once its parent is. The parent is synced even when `dir` was
  # there already, as whoever made it may have died before doing so.
  defp mkdir_durable(dir) do
    parent = Path.dirname(dir)

    made =
      with {:error, :enoent} when parent != dir <- File.mkdir(dir),
           :ok <- mkdir_durable(parent),
           do: File.mkdir(dir)

    case made do
      # Ancestors may not be ours to sync: best-effort there, strict for the
      # lease's own directory in `taken/2`.
      :ok -> sync_dir(parent, true)
      {:error, :eexist} -> if File.dir?(dir), do: sync_dir(parent, true), else: {:error, :enotdir}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_dir(dir, best_effort \\ false) do
    with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]) do
      result =
        case :file.sync(fd) do
          {:error, reason} when best_effort and reason in [:einval, :eacces, :eperm] -> :ok
          {:error, :einval} -> :ok
          synced -> synced
        end

      _ = :file.close(fd)
      result
    end
  else
    {:error, reason} when best_effort and reason in [:eacces, :eperm, :einval, :enoent] -> :ok
    other -> other
  end

  # What a claim says of the calling process, which others need to tell whether it still lives.
  defp identity(proc) do
    started = start_time(proc, System.pid())
    boot = boot_id(proc)

    if started && boot not in [nil, ""] do
      {:ok,
       %{
         "os_pid" => Integer.to_string(System.pid()),
         "started" => started,
         "boot" => boot,
         "process" => List.to_string(:erlang.pid_to_list(self()))
       }}
    else
      Logger.error("no lease is given: #{proc} does not say which processes live (Linux only)")
      {:error, :no_proc}
    end
  end

  defp claim(dir, epoch, self) do
    draft = Path.join(dir, "lease.draft.#{System.pid()}.#{System.unique_integer([:positive])}")

    claim = JSON.encode!(self)

    with :ok <- File.write(draft, claim, [:sync]) do
      result = File.ln(draft, file(dir, epoch))
      _ = File.rm(draft)

      case result do
        :ok ->
          taken(dir, %__MODULE__{dir: dir, epoch: epoch, claim: claim})

        {:error, :eexist} ->
          {:error, :locked}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # A claimant that was slow may be given an epoch whose file was pruned. It is not the holder.
  defp taken(dir, %__MODULE__{epoch: epoch} = lease) do
    # The link is durable only once the directory is. A lease that is not is given back.
    with true <- highest(dir) == epoch,
         :ok <- sync_dir(dir),
         # The directory's own entry is durable only once its parent is: whoever made
         # `dir` may have died before syncing it, which would lose the lease file.
         :ok <- sync_dir(Path.dirname(dir)) do
      prune(dir, epoch)
      {:ok, lease}
    else
      failed ->
        _ = File.rm(file(dir, epoch))
        if failed == false, do: {:error, :locked}, else: failed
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

  defp alive?(
         %{"os_pid" => os_pid, "started" => started, "boot" => boot, "process" => process},
         proc,
         current_boot
       )
       when (is_binary(os_pid) or is_integer(os_pid)) and is_binary(process) do
    # Claims written by older code hold the pid as an integer; read it as the string it names.
    os_pid = to_string(os_pid)

    cond do
      boot != current_boot or start_time(proc, os_pid) != started -> false
      # This BEAM: the holder is one of its processes, which may have died since.
      os_pid == Integer.to_string(System.pid()) -> process_alive?(process)
      true -> true
    end
  end

  defp alive?(_unreadable, _proc, _boot), do: false

  # A name that is no process of this node holds nothing.
  defp process_alive?(process) do
    Process.alive?(:erlang.list_to_pid(String.to_charlist(process)))
  rescue
    ArgumentError -> false
  end

  # The 22nd field of /proc/<pid>/stat, counted after the name, which may hold spaces.
  defp start_time(proc, os_pid) do
    case File.read("#{proc}/#{os_pid}/stat") do
      {:ok, stat} ->
        stat |> String.split(")") |> List.last() |> String.split() |> Enum.at(19)

      {:error, _reason} ->
        nil
    end
  end

  defp boot_id(proc) do
    case File.read("#{proc}/sys/kernel/random/boot_id") do
      {:ok, id} -> String.trim(id)
      {:error, _reason} -> nil
    end
  end
end
