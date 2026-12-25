# Origin: wanda
defmodule Wanda.JournalTest do
  use ExUnit.Case, async: true

  alias Wanda.{Journal, Lease}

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

  test "commits come back in order, and the next one follows them", context do
    context |> written(3) |> Journal.close()

    assert {:ok, journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1, 2, 3]
    assert Enum.map(commits, & &1.seq) == [0, 1, 2]
    assert {:ok, _journal, %{seq: 3}} = Journal.commit(journal, [%{"n" => 4}])
  end

  test "a last frame that a crash cut short is removed", context do
    context |> written(2) |> Journal.close()
    file = Journal.path(context.dir)
    whole = File.read!(file)

    for cut <- [1, 5, 9] do
      File.write!(file, whole <> binary_part(whole, 0, cut))
      assert {:ok, journal, commits} = Journal.open(context.dir, context.lease)
      assert numbers(commits) == [1, 2]
      Journal.close(journal)
      assert File.read!(file) == whole
    end
  end

  test "zeros after the last frame are removed", context do
    context |> written(2) |> Journal.close()
    File.write!(Journal.path(context.dir), :binary.copy(<<0>>, 4096), [:append])

    assert {:ok, _journal, commits} = Journal.open(context.dir, context.lease)
    assert numbers(commits) == [1, 2]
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

  test "a damaged length does not take the later commits with it", context do
    context |> written(3) |> Journal.close()
    file = Journal.path(context.dir)
    <<_length::32, rest::binary>> = bytes = File.read!(file)

    # A length that reaches past the end of the file, and one that reaches exactly to it.
    for length <- [byte_size(bytes), byte_size(bytes) - 8] do
      damaged = <<length::32>> <> rest
      File.write!(file, damaged)

      assert Journal.open(context.dir, context.lease) == {:error, :corrupt}
      assert Journal.read(context.dir) == {:error, :corrupt}
      assert File.read!(file) == damaged
    end
  end

  test "a journal whose commits do not follow each other is refused", context do
    context |> written(2) |> Journal.close()
    file = Journal.path(context.dir)
    File.write!(file, File.read!(file), [:append])

    assert Journal.read(context.dir) == {:error, :corrupt}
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
