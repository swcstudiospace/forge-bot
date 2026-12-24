# Origin: wanda
defmodule Wanda.Journal do
  @moduledoc """
  The append-only log of one session (SPEC section 8.1).

  The file is a run of frames: a 4-byte length, a CRC-32 of the length, a CRC-32 of the payload and
  a JSON payload. One frame is one commit, so its entries are all there after a crash or none of
  them is. A commit returns only once the bytes are durable. The length has its own checksum so that
  a damaged one is not taken for a write that a crash cut short, which would drop all that follows.
  Frames written before the length carried a checksum have only the payload's CRC (an 8-byte
  header); those are still read, so an existing journal opens after an upgrade.

  Only the holder of the session's `Wanda.Lease` writes. Each commit first checks that the lease
  is still held and that the file ends where this writer left it, so that two writers cannot
  interleave.
  """

  alias Wanda.Lease

  require Logger

  @file_name "journal.log"
  @header 12
  @legacy_header 8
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

  defp parse(bytes), do: parse(bytes, 0, [], :either)

  defp parse(<<>>, at, commits, _hint), do: {:ok, Enum.reverse(commits), at}

  # A whole frame is taken under either header, so a journal written before the length
  # carried a checksum (and one appended to since) still opens. But a legacy header is
  # never taken after a new-format frame, nor when the length's checksum claims the new
  # format: a damaged new frame must be torn or corrupt, not reinterpreted as a legacy
  # frame shifted by four bytes. The format of the frames before a cut one only judges
  # that cut: the bytes of a header a crash stopped halfway cannot prove which checksum
  # they were leading up to.
  defp parse(<<size::32, second::32, third::32, rest::binary>> = frame, at, commits, hint) do
    legacy_rest = <<third::32, rest::binary>>

    cond do
      # Zero fill after the last frame is a crash leftover, of any length.
      zeros?(frame) ->
        {:ok, Enum.reverse(commits), at}

      true ->
        case {size_crc?(size, second), whole(rest, size, third),
              whole(legacy_rest, size, second)} do
          {true, {:ok, payload, later}, _legacy} ->
            case decode(payload, length_of(commits)) do
              {:ok, commit} -> parse(later, at + @header + size, [commit | commits], :new)
              {:error, :corrupt} -> {:error, :corrupt}
            end

          {false, _new_whole, {:ok, payload, later}} ->
            case decode(payload, length_of(commits)) do
              {:ok, commit} ->
                parse(later, at + @legacy_header + size, [commit | commits], :legacy)

              {:error, :corrupt} ->
                {:error, :corrupt}
            end

          # The length is sound: the payload is not all there, or it is damaged and
          # only the last frame can be one a crash left that way.
          {true, :error, :error} ->
            # Torn if the payload never fully arrived, is zero fill a crash left, or
            # is the last frame whole in length: a crash can persist the whole header
            # and a full-length payload whose unwritten tail is old bytes, which
            # fails the CRC. Only a bad payload with more behind it is corruption.
            if byte_size(rest) < size or byte_size(rest) == size or
                 (zeros?(binary_part(rest, 0, size)) and
                    zeros?(binary_part(rest, size, byte_size(rest) - size))) do
              {:ok, Enum.reverse(commits), at}
            else
              {:error, :corrupt}
            end

          _neither ->
            cond do
              # A legacy last frame whole in length whose CRC fails is likewise a
              # crash-torn write, on the same terms as the case above.
              hint in [:legacy, :either] and size in 1..@max_frame and
                  byte_size(legacy_rest) == size ->
                {:ok, Enum.reverse(commits), at}

              hint in [:legacy, :either] and size in 1..@max_frame and
                  byte_size(legacy_rest) < size ->
                {:ok, Enum.reverse(commits), at}

              true ->
                {:error, :corrupt}
            end
        end
    end
  end

  # Less than a header: the last write was cut, if what is there could be the start of a
  # header for a frame that fits, or is zero fill a crash left past the last frame.
  # Anything else is damaged, not torn.
  defp parse(short, at, commits, hint) do
    if zeros?(short) or short_header?(short, hint),
      do: {:ok, Enum.reverse(commits), at},
      else: {:error, :corrupt}
  end

  defp size_crc?(size, second), do: :erlang.crc32(<<size::32>>) == second

  # A whole payload under a header of `size` bytes whose CRC is `crc`, and what follows it.
  defp whole(rest, size, crc)
       when size >= 1 and size <= @max_frame and byte_size(rest) >= size do
    <<payload::binary-size(size), later::binary>> = rest
    if :erlang.crc32(payload) == crc, do: {:ok, payload, later}, else: :error
  end

  defp whole(_rest, _size, _crc), do: :error

  # Fewer than 4 bytes: the bytes seen must be the high bytes of some size from 1 to
  # `@max_frame` (the length leads both headers).
  defp short_header?(bytes, _hint) when byte_size(bytes) < 4 do
    <<head::unsigned-size(8 * byte_size(bytes))>> = bytes
    shift = 8 * (4 - byte_size(bytes))
    low = head <<< shift
    high = low + (1 <<< shift) - 1
    # A size must lie in the range the bytes seen allow, and be at least 1: a lone
    # 0x00 allows 0..255, of which only the zero fill handled by the caller counts.
    low >= 1 and low <= @max_frame and high >= 1
  end

  defp short_header?(<<size::32, rest::binary>>, hint) do
    cond do
      size < 1 or size > @max_frame ->
        false

      # Either header cut short: a legacy header (CRC or payload short) or a new
      # header whose length CRC prefix matches and whose payload is not all there.
      # The first frame may be either format, so both readings are tried.
      true ->
        new_torn?(size, rest) or
          (hint in [:legacy, :either] and
             (byte_size(rest) < 4 or byte_size(rest) - 4 < size))
    end
  end

  defp new_torn?(size, rest) do
    crc_prefix?(size, rest) and byte_size(rest) < 4 + size
  end

  # The bytes after the length may run past the length's CRC into the next one, whose
  # value a cut payload cannot yet prove: only the CRC's own bytes are compared.
  defp crc_prefix?(size, rest) do
    crc = <<:erlang.crc32(<<size::32>>)::32>>
    seen = min(byte_size(rest), 4)
    binary_part(crc, 0, seen) == binary_part(rest, 0, seen)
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
    # A cut syncs `dir` itself (for `journal.log.torn`). An unchanged existing
    # log needs no sync; an empty one may be new, so its directory is synced.
    # Its parents are not: the lease synced the parent when it made the
    # directory, and an ancestor the host does not own may refuse a sync it need not answer for.
    with :ok <- cut(fd, dir, file, size, bytes) do
      if byte_size(bytes) == size and size > 0, do: :ok, else: sync_path(dir)
    end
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

  # A new file is durable only once its directory is. The session's directory is ours
  # to sync; its parents were synced by whoever made it (the lease), and higher ones
  # may not be ours to open, let alone sync, so opening does not fail on them.
  defp sync_path(dir) do
    sync_dir(Path.expand(dir))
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
