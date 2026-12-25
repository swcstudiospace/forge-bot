# Origin: forge
defmodule Forge.Journal do
  @moduledoc """
  The append-only log of one session (SPEC section 8.1).

  The file is a run of frames: a 4-byte length, a 4-byte CRC-32 and a JSON payload. One frame is one
  commit, so its entries are all there after a crash or none of them is. A commit returns only once
  the bytes are durable.

  Only the holder of the session's `Forge.Lease` writes. Each commit first checks that the lease
  is still held and that the file ends where this writer left it, so that two writers cannot
  interleave.
  """

  alias Forge.Lease

  @file_name "journal.log"
  @max_frame 16 * 1_048_576

  @enforce_keys [:fd, :lease, :size, :seq]
  defstruct [:fd, :lease, :size, :seq]

  @type entry :: %{required(String.t()) => term()}
  @type commit :: %{seq: non_neg_integer(), at: integer(), entries: [entry()]}
  @type t :: %__MODULE__{
          fd: :file.io_device(),
          lease: Lease.t(),
          size: non_neg_integer(),
          seq: non_neg_integer()
        }

  @doc "The journal's file in a session's directory."
  @spec path(Path.t()) :: Path.t()
  def path(dir), do: Path.join(dir, @file_name)

  @doc """
  Opens the journal for writing and gives its commits. A last frame that a crash cut short is
  removed. A damaged frame with more behind it is `:corrupt`, and nothing is changed; this holds too
  when the damage is to the length, so that the frame seems to reach the end of the file.
  """
  @spec open(Path.t(), Lease.t()) :: {:ok, t(), [commit()]} | {:error, term()}
  def open(dir, %Lease{} = lease) do
    file = path(dir)
    created = not File.exists?(file)

    with {:ok, bytes} <- contents(file),
         {:ok, commits, size} <- parse(bytes),
         {:ok, fd} <- :file.open(file, [:read, :write, :raw, :binary]) do
      case ready(fd, dir, created, size, byte_size(bytes)) do
        :ok ->
          seq =
            case List.last(commits) do
              nil -> 0
              last -> last.seq + 1
            end

          {:ok, %__MODULE__{fd: fd, lease: lease, size: size, seq: seq}, commits}

        {:error, reason} ->
          _ = :file.close(fd)
          {:error, reason}
      end
    end
  end

  @doc "The commits of a journal that another process may be writing. Nothing is changed."
  @spec read(Path.t()) :: {:ok, [commit()]} | {:error, term()}
  def read(dir) do
    with {:ok, bytes} <- contents(path(dir)),
         {:ok, commits, _size} <- parse(bytes) do
      {:ok, commits}
    end
  end

  @doc "Appends one commit and makes it durable."
  @spec commit(t(), [entry()]) :: {:ok, t(), commit()} | {:error, term()}
  def commit(%__MODULE__{} = journal, entries) when is_list(entries) and entries != [] do
    commit = %{seq: journal.seq, at: System.os_time(:millisecond), entries: entries}

    payload =
      JSON.encode!(%{
        "seq" => commit.seq,
        "parent" => commit.seq - 1,
        "at" => commit.at,
        "entries" => entries
      })

    size = byte_size(payload)
    frame = [<<size::32, :erlang.crc32(payload)::32>>, payload]

    with :ok <- if(size <= @max_frame, do: :ok, else: {:error, :commit_too_large}),
         :ok <- fenced(journal),
         :ok <- :file.pwrite(journal.fd, journal.size, frame),
         :ok <- :file.datasync(journal.fd) do
      {:ok, %{journal | size: journal.size + 8 + size, seq: journal.seq + 1}, commit}
    end
  end

  @spec close(t()) :: :ok
  def close(%__MODULE__{fd: fd}) do
    _ = :file.close(fd)
    :ok
  end

  defp fenced(%__MODULE__{lease: lease, fd: fd, size: size}) do
    cond do
      not Lease.held?(lease) -> {:error, :superseded}
      :file.position(fd, :eof) != {:ok, size} -> {:error, :conflict}
      true -> :ok
    end
  end

  defp contents(file) do
    case File.read(file) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> {:ok, ""}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse(bytes), do: parse(bytes, 0, [])

  defp parse(<<>>, at, commits), do: {:ok, Enum.reverse(commits), at}

  defp parse(<<size::32, crc::32, payload::binary-size(size), rest::binary>>, at, commits)
       when size <= @max_frame do
    with true <- :erlang.crc32(payload) == crc,
         {:ok, %{"seq" => seq, "at" => time, "entries" => entries}} <- JSON.decode(payload),
         # Commits are numbered without a gap, so that none can be lost or repeated unnoticed.
         true <- seq == length_of(commits) do
      commit = %{seq: seq, at: time, entries: entries}
      parse(rest, at + 8 + size, [commit | commits])
    else
      # Only the last frame can be one that a crash left half written.
      _damaged ->
        if zeros?(rest),
          do: cut_tail(<<size::32, crc::32, payload::binary, rest::binary>>, at, commits),
          else: {:error, :corrupt}
    end
  end

  # A length that is not all there: the last write was cut, unless the length is what is damaged.
  defp parse(<<size::32, _crc::32, rest::binary>> = tail, at, commits)
       when size <= @max_frame and byte_size(rest) < size,
       do: cut_tail(tail, at, commits)

  defp parse(short, at, commits) when byte_size(short) < 8, do: {:ok, Enum.reverse(commits), at}
  defp parse(_other, _at, _commits), do: {:error, :corrupt}

  # What is left from `at` can be removed only if no commit that follows it is in there.
  defp cut_tail(tail, at, commits) do
    if later_commit?(tail, length_of(commits)),
      do: {:error, :corrupt},
      else: {:ok, Enum.reverse(commits), at}
  end

  # A payload starts with `{"`. A header never occurs within one: its first byte is below a space,
  # which JSON text does not hold.
  defp later_commit?(tail, seq) do
    tail
    |> :binary.matches("{\"")
    |> Enum.any?(fn
      {start, _length} when start >= 8 ->
        case binary_part(tail, start - 8, byte_size(tail) - start + 8) do
          <<size::32, crc::32, payload::binary-size(size), _rest::binary>>
          when size <= @max_frame ->
            :erlang.crc32(payload) == crc and
              match?({:ok, %{"seq" => later}} when later > seq, JSON.decode(payload))

          _not_a_frame ->
            false
        end

      _in_the_header ->
        false
    end)
  end

  defp ready(fd, dir, created, size, length) do
    with :ok <- cut(fd, size, length),
         do: if(created, do: sync_dir(dir), else: :ok)
  end

  # The commits read so far, newest first.
  defp length_of([]), do: 0
  defp length_of([%{seq: seq} | _earlier]), do: seq + 1

  # A crash can leave a file longer than what reached it, filled with zeros.
  defp zeros?(bytes), do: bytes == :binary.copy(<<0>>, byte_size(bytes))

  defp cut(_fd, size, size), do: :ok

  defp cut(fd, size, _length) do
    with {:ok, ^size} <- :file.position(fd, size),
         :ok <- :file.truncate(fd),
         do: :file.datasync(fd)
  end

  # A new file is durable only once its directory is.
  defp sync_dir(dir) do
    with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]) do
      result = :file.sync(fd)
      _ = :file.close(fd)
      result
    end
  end
end
