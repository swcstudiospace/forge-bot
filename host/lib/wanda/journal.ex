# Origin: wanda
defmodule Wanda.Journal do
  @moduledoc """
  The append-only log of one session (SPEC section 8.1).

  The file is a run of frames: a 4-byte length, a CRC-32 of the length, a CRC-32 of the payload and
  a JSON payload. One frame is one commit, so its entries are all there after a crash or none of
  them is. A commit returns only once the bytes are durable. The length has its own checksum so that
  a damaged one is not taken for a write that a crash cut short, which would drop all that follows.

  Only the holder of the session's `Wanda.Lease` writes. Each commit first checks that the lease
  is still held and that the file ends where this writer left it, so that two writers cannot
  interleave.
  """

  alias Wanda.Lease

  require Logger

  @file_name "journal.log"
  @header 12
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
  removed: its bytes are logged and appended to `journal.log.torn`. A damaged frame with more behind
  it is `:corrupt`, and nothing is changed.
  """
  @spec open(Path.t(), Lease.t()) :: {:ok, t(), [commit()]} | {:error, term()}
  def open(dir, %Lease{} = lease) do
    file = path(dir)

    with {:ok, bytes} <- contents(file),
         {:ok, commits, size} <- parse(bytes),
         {:ok, fd} <- :file.open(file, [:read, :write, :raw, :binary]) do
      case ready(fd, dir, file, size, bytes) do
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

  @doc """
  Appends one commit and makes it durable.

  After an error other than `:commit_too_large`, drop this `t:t/0`: part of the frame may be in the
  file. Close it and open the journal again.
  """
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
    frame = [<<size::32, :erlang.crc32(<<size::32>>)::32, :erlang.crc32(payload)::32>>, payload]

    with :ok <- if(size <= @max_frame, do: :ok, else: {:error, :commit_too_large}),
         :ok <- fenced(journal),
         :ok <- :file.pwrite(journal.fd, journal.size, frame),
         :ok <- :file.datasync(journal.fd) do
      {:ok, %{journal | size: journal.size + @header + size, seq: journal.seq + 1}, commit}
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

  defp parse(<<size::32, size_crc::32, crc::32, rest::binary>>, at, commits) do
    cond do
      # Zero fill after the last frame is a crash leftovers; a damaged header is not,
      # even when nothing but zeros follows it.
      :erlang.crc32(<<size::32>>) != size_crc ->
        if size == 0 and size_crc == 0 and crc == 0,
          do: torn(rest, at, commits),
          else: {:error, :corrupt}

      size > @max_frame ->
        {:error, :corrupt}

      # The length is sound and the payload is not all there: the last write was cut.
      byte_size(rest) < size ->
        {:ok, Enum.reverse(commits), at}

      true ->
        <<payload::binary-size(size), later::binary>> = rest

        if :erlang.crc32(payload) == crc do
          # A payload that passes its checksum was written whole, so a bad one is no torn write.
          with {:ok, commit} <- decode(payload, length_of(commits)),
               do: parse(later, at + @header + size, [commit | commits])
        else
          torn(later, at, commits)
        end
    end
  end

  # Less than a header: the last write was cut, if what is there could be the start of a
  # header for a frame that fits. Anything else is damaged, not torn.
  defp parse(short, at, commits) do
    if short_header?(short),
      do: {:ok, Enum.reverse(commits), at},
      else: {:error, :corrupt}
  end

  # Fewer than 4 bytes: the bytes seen must be the high bytes of some size from 1 to
  # `@max_frame`. An all-zero tail is not: a frame's size is never 0, and zero fill is
  # only trusted at a whole header or more, so a short zero tail is damage, not a tear.
  defp short_header?(bytes) when byte_size(bytes) < 4 do
    if bytes == :binary.copy(<<0>>, byte_size(bytes)) do
      false
    else
      <<head::unsigned-size(8 * byte_size(bytes))>> = bytes
      shift = 8 * (4 - byte_size(bytes))
      low = head <<< shift
      high = low + (1 <<< shift) - 1
      low <= @max_frame and high >= 1
    end
  end

  defp short_header?(<<size::32, rest::binary>>) do
    size >= 1 and size <= @max_frame and crc_prefix?(size, rest)
  end

  defp crc_prefix?(_size, <<>>), do: true

  defp crc_prefix?(size, rest) do
    crc = <<:erlang.crc32(<<size::32>>)::32>>
    binary_part(crc, 0, byte_size(rest)) == rest
  end

  # Only the last frame can be one that a crash left half written.
  defp torn(behind, at, commits) do
    if zeros?(behind), do: {:ok, Enum.reverse(commits), at}, else: {:error, :corrupt}
  end

  # Commits are numbered without a gap, so that none can be lost or repeated unnoticed.
  defp decode(payload, seq) do
    case JSON.decode(payload) do
      {:ok, %{"seq" => ^seq, "parent" => parent, "at" => at, "entries" => entries}}
      when parent == seq - 1 and is_list(entries) ->
        {:ok, %{seq: seq, at: at, entries: entries}}

      _other ->
        {:error, :corrupt}
    end
  end

  defp ready(fd, dir, file, size, bytes) do
    # An empty log may be new, or left by a process that died before its directory was durable.
    # A cut may also have newly created `journal.log.torn`, whose entry in `dir` must be durable
    # before this returns, so the path is synced on every open, not only an empty journal's.
    with :ok <- cut(fd, dir, file, size, bytes),
         do: sync_path(dir)
  end

  # The commits read so far, newest first.
  defp length_of([]), do: 0
  defp length_of([%{seq: seq} | _earlier]), do: seq + 1

  # A crash can leave a file longer than what reached it, filled with zeros.
  defp zeros?(bytes), do: bytes == :binary.copy(<<0>>, byte_size(bytes))

  defp cut(_fd, _dir, _file, size, bytes) when byte_size(bytes) == size, do: :ok

  defp cut(fd, dir, file, size, bytes) do
    tail = binary_part(bytes, size, byte_size(bytes) - size)
    torn = file <> ".torn"

    Logger.error(
      "journal #{file}: cutting #{byte_size(tail)} bytes at offset #{size}, kept in #{torn}"
    )

    # The copy is durable before the bytes leave the journal.
    with :ok <- keep(torn, tail),
         :ok <- sync_dir(dir),
         {:ok, ^size} <- :file.position(fd, size),
         :ok <- :file.truncate(fd),
         do: :file.datasync(fd)
  end

  defp keep(file, bytes) do
    with {:ok, fd} <- :file.open(file, [:append, :raw, :binary]) do
      result = with :ok <- :file.write(fd, bytes), do: :file.datasync(fd)
      _ = :file.close(fd)
      result
    end
  end

  # A new file is durable only once its directory is, and that only once its parents are. The
  # session's directory and the root above it must sync. Higher ones may not be ours to open.
  defp sync_path(dir) do
    dir = Path.expand(dir)
    root = Path.dirname(dir)

    # Every ancestor is synced and any failure is reported: silently skipping one would
    # claim durability that a crash could still take away.
    with :ok <- sync_dir(dir),
         :ok <- sync_dir(root) do
      Enum.reduce_while(above(root), :ok, fn ancestor, :ok ->
        case sync_dir(ancestor) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp above(dir) do
    case Path.dirname(dir) do
      ^dir -> []
      parent -> [parent | above(parent)]
    end
  end

  defp sync_dir(dir) do
    with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]) do
      # A filesystem that cannot sync a directory (`:einval`) has nothing to sync with;
      # any other failure is reported to the caller.
      result =
        case :file.sync(fd) do
          {:error, :einval} -> :ok
          synced -> synced
        end
      _ = :file.close(fd)
      result
    end
  end
end
