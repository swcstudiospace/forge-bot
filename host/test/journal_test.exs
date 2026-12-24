# Origin: wanda
defmodule Wanda.JournalTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Wanda.{Journal, Lease}

  @moduletag :capture_log

  setup do
    dir =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "journal-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, lease} = Lease.acquire(dir)
    %{dir: dir, lease: lease}
  end

  defp written(%{dir: dir, lease: lease}, count) do
    {:ok, journal, _commits} = Journal.open(dir, lease)

    Enum.reduce(1..count, journal, fn number, journal ->
      {:ok, journal, _commit} = Journal.commit(journal, [%{"kind" => "note", "n" => number}])
      journal
    end)
  end

  defp numbers(commits), do: for(%{entries: [%{"n" => number}]} <- commits, do: number)

  defp torn(dir), do: Journal.path(dir) <> ".torn"

  defp frame(commit) do
    payload = JSON.encode!(commit)
    size = byte_size(payload)
    [<<size::32, :erlang.crc32(<<size::32>>)::32, :erlang.crc32(payload)::32>>, payload]
  end

  test "commits come back in order, and the next one follows them", context do
    context |> written(3) |> Journal.close()

    assert {:ok, journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1, 2, 3]
    assert Enum.map(commits, & &1.seq) == [0, 1, 2]
    assert {:ok, _journal, %{seq: 3}} = Journal.commit(journal, [%{"n" => 4}])
  end

  test "a last frame that a crash cut short is removed and kept aside", context do
    context |> written(2) |> Journal.close()
    file = Journal.path(context.dir)
    whole = File.read!(file)

    # Cuts inside the header, just after it and inside the payload.
    for cut <- [5, 9, 12, 20] do
      File.rm_rf!(torn(context.dir))
      File.write!(file, whole <> binary_part(whole, 0, cut))

      {opened, log} = with_log(fn -> Journal.open(context.dir, context.lease) end)

      assert {:ok, journal, commits} = opened
      assert numbers(commits) == [1, 2]
      Journal.close(journal)
      assert File.read!(file) == whole
      assert File.read!(torn(context.dir)) == binary_part(whole, 0, cut)
      assert log =~ "journal #{file}: cutting #{cut} bytes at offset #{byte_size(whole)}"
    end
  end

  test "a second cut appends to journal.log.torn instead of overwriting it", context do
    context |> written(2) |> Journal.close()
    file = Journal.path(context.dir)
    whole = File.read!(file)
    File.rm_rf!(torn(context.dir))

    for cut <- [5, 9] do
      File.write!(file, whole <> binary_part(whole, 0, cut))
      assert {:ok, journal, _commits} = Journal.open(context.dir, context.lease)
      Journal.close(journal)
    end

    assert File.read!(torn(context.dir)) ==
             binary_part(whole, 0, 5) <> binary_part(whole, 0, 9)
  end

  test "a complete last frame with a damaged payload is cut, not bricked", context do
    # A crash can persist the whole header and a full-length payload whose
    # unwritten tail is old bytes: that last frame is torn, and opening cuts it
    # rather than refusing the journal for good. Damage with frames behind it
    # stays corrupt (see "a damaged frame with more behind it is not repaired").
    context |> written(2) |> Journal.close()
    file = Journal.path(context.dir)
    whole = File.read!(file)
    <<first::32, _::binary>> = whole
    second = 12 + first
    <<kept::binary-size(second), last::binary>> = whole
    body = byte_size(last) - 1
    <<head::binary-size(body), byte>> = last
    damaged = head <> <<Bitwise.bxor(byte, 1)>>
    File.write!(file, kept <> damaged)

    assert {:ok, journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1]
    Journal.close(journal)
    assert File.read!(file) == kept
    assert File.read!(torn(context.dir)) == damaged
  end

  test "zeros after the last frame are removed", context do
    context |> written(2) |> Journal.close()
    File.write!(Journal.path(context.dir), :binary.copy(<<0>>, 4096), [:append])

    assert {:ok, _journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1, 2]
    assert File.read!(torn(context.dir)) == :binary.copy(<<0>>, 4096)
  end

  test "a short zero tail after the last frame is removed, not corruption", context do
    context |> written(2) |> Journal.close()
    file = Journal.path(context.dir)
    whole = File.read!(file)

    for count <- [1, 5, 11] do
      File.rm_rf!(torn(context.dir))
      File.write!(file, whole <> :binary.copy(<<0>>, count))

      assert {:ok, journal, commits} = Journal.open(context.dir, context.lease)
      assert numbers(commits) == [1, 2]
      Journal.close(journal)
      assert File.read!(file) == whole
      assert File.read!(torn(context.dir)) == :binary.copy(<<0>>, count)
    end
  end

  test "frames written under the old header still open, and new commits follow them", context do
    legacy = fn commit ->
      payload = JSON.encode!(commit)
      size = byte_size(payload)
      [<<size::32, :erlang.crc32(payload)::32>>, payload]
    end

    file = Journal.path(context.dir)

    File.write!(
      file,
      Enum.flat_map(
        [
          %{"seq" => 0, "parent" => -1, "at" => 0, "entries" => [%{"n" => 1}]},
          %{"seq" => 1, "parent" => 0, "at" => 0, "entries" => [%{"n" => 2}]}
        ],
        legacy
      )
    )

    assert {:ok, journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1, 2]
    assert {:ok, journal, %{seq: 2}} = Journal.commit(journal, [%{"n" => 3}])
    Journal.close(journal)

    assert {:ok, _journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1, 2, 3]
  end

  test "a legacy frame after a new-format frame still opens on its CRC and seq", context do
    # A downgraded writer appended it whole: its payload CRC and the seq chain
    # prove it, so re-upgrade reads it instead of bricking the journal.
    context |> written(1) |> Journal.close()
    file = Journal.path(context.dir)

    payload =
      JSON.encode!(%{"seq" => 1, "parent" => 0, "at" => 0, "entries" => [%{"n" => 2}]})

    size = byte_size(payload)
    legacy = [<<size::32, :erlang.crc32(payload)::32>>, payload]
    File.write!(file, legacy, [:append])

    assert {:ok, journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1, 2]
    assert {:ok, _journal, %{seq: 2}} = Journal.commit(journal, [%{"n" => 3}])
  end

  test "a damaged length in the middle cuts nothing", context do
    context |> written(3) |> Journal.close()
    file = Journal.path(context.dir)
    <<first::32, _::binary>> = bytes = File.read!(file)
    # The second frame now claims 8 MiB more than it has, more than the file holds.
    length_byte = 12 + first + 1
    <<head::binary-size(length_byte), byte, rest::binary>> = bytes
    damaged = head <> <<Bitwise.bxor(byte, 0x80)>> <> rest
    File.write!(file, damaged)

    assert Journal.open(context.dir, context.lease) == {:error, :corrupt}
    assert Journal.read(context.dir) == {:error, :corrupt}
    assert File.read!(file) == damaged
    refute File.exists?(torn(context.dir))
  end

  test "a damaged frame with more behind it is not repaired", context do
    context |> written(3) |> Journal.close()
    file = Journal.path(context.dir)
    <<head::binary-size(12), byte, rest::binary>> = File.read!(file)
    damaged = head <> <<Bitwise.bxor(byte, 1)>> <> rest
    File.write!(file, damaged)

    assert Journal.open(context.dir, context.lease) == {:error, :corrupt}
    assert Journal.read(context.dir) == {:error, :corrupt}
    assert File.read!(file) == damaged
  end

  test "a journal whose commits do not follow each other is refused", context do
    context |> written(2) |> Journal.close()
    file = Journal.path(context.dir)
    File.write!(file, File.read!(file), [:append])

    assert Journal.read(context.dir) == {:error, :corrupt}
  end

  test "a whole frame that does not name its parent is refused", context do
    file = Journal.path(context.dir)
    File.write!(file, frame(%{"seq" => 0, "parent" => 7, "at" => 0, "entries" => []}))

    assert Journal.open(context.dir, context.lease) == {:error, :corrupt}
    refute File.exists?(torn(context.dir))
  end

  test "a commit that is too large is refused and nothing is written", context do
    journal = written(context, 1)
    before = File.read!(Journal.path(context.dir))
    large = String.duplicate("a", 16 * 1_048_576)

    assert Journal.commit(journal, [%{"n" => large}]) == {:error, :commit_too_large}
    assert File.read!(Journal.path(context.dir)) == before
    assert {:ok, _journal, %{seq: 1}} = Journal.commit(journal, [%{"n" => 2}])
  end

  test "a writer whose lease was taken can no longer write", context do
    journal = written(context, 1)
    Lease.release(context.lease)
    {:ok, _later} = Lease.acquire(context.dir)

    assert Journal.commit(journal, [%{"n" => 2}]) == {:error, :superseded}
  end

  test "a writer that released its lease can no longer write", context do
    journal = written(context, 1)
    Lease.release(context.lease)

    assert Journal.commit(journal, [%{"n" => 2}]) == {:error, :superseded}
  end

  test "a writer does not write over what it has not seen", context do
    journal = written(context, 1)
    File.write!(Journal.path(context.dir), "another writer", [:append])

    assert Journal.commit(journal, [%{"n" => 2}]) == {:error, :conflict}
  end
end
