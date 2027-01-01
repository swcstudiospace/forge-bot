# Origin: wanda
defmodule Wanda.HistoryTest do
  use ExUnit.Case, async: true

  alias Wanda.{History, Host, Journal, Lease}

  @moduletag :capture_log

  # The result of `c1`, far longer than one page, in two-byte characters.
  @long "port = 4817 " <> String.duplicate("é", 10_000)

  setup do
    dir =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "history-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, lease} = Lease.acquire(dir)
    {:ok, journal, _commits} = Journal.open(dir, lease)

    commits = [
      [
        %{
          "kind" => "accepted",
          "id" => "u1",
          "lane" => "steering",
          "source" => "operator",
          "content" => "The launch code is KIWI-42 (naïve)."
        },
        %{"kind" => "turn_started", "run_id" => "s.1"},
        %{"kind" => "input", "id" => "u1", "lane" => "steering", "source" => "operator"},
        assistant("Reading it.", call("c1", "read", %{"path" => "config/début.toml"}))
      ],
      outcome("c1", "read", @long),
      [assistant("", call("c2", "history_search", %{"query" => "kiwi-42"}))],
      outcome("c2", "history_search", "The launch code is KIWI-42"),
      [
        %{"kind" => "compacted", "drop" => [2], "trim" => []},
        %{"kind" => "compacted", "cut" => [0, 3], "summary" => "gone", "by" => "fallback"}
      ]
    ]

    Enum.reduce(commits, journal, fn entries, journal ->
      {:ok, journal, _commit} = Journal.commit(journal, entries)
      journal
    end)

    %{dir: dir}
  end

  defp call(id, name, args), do: %{"id" => id, "name" => name, "args" => args}

  defp assistant(text, call),
    do: %{"kind" => "assistant", "text" => text, "calls" => [call], "stop" => "tool_use"}

  defp outcome(id, name, content),
    do: [
      %{"kind" => "outcome", "id" => id, "ok" => true, "content" => content},
      %{"kind" => "result", "id" => id, "name" => name, "status" => "ok"}
    ]

  defp found(dir, query) do
    {:ok, %{"matches" => matches, "total" => total}} = History.run(%{"query" => query}, dir)
    assert total == length(matches)
    matches
  end

  defp pages(args, dir, offset) do
    {:ok, page} = History.run(Map.put(args, "offset", offset), dir)
    assert byte_size(page["text"]) <= 8_000
    assert String.valid?(page["text"])

    case page["next_offset"] do
      nil -> [page["text"]]
      next when next > offset -> [page["text"] | pages(args, dir, next)]
    end
  end

  test "a query finds what was compacted away, but not the search's own rows", %{dir: dir} do
    assert [%{"row" => 0, "role" => "user", "id" => "u1", "snippet" => snippet}] =
             found(dir, "kiwi-42")

    assert snippet =~ "KIWI-42"

    assert [%{"row" => 2, "role" => "tool", "id" => "c1", "name" => "read", "snippet" => long}] =
             found(dir, "PORT = 4817")

    assert String.valid?(long) and byte_size(long) < 500

    assert [%{"row" => 1, "role" => "assistant"}] = found(dir, "DÉBUT.toml")
  end

  test "a query is matched as written and not as a pattern", %{dir: dir} do
    assert [%{"row" => 0}] = found(dir, "(naïve).")
    assert found(dir, "KIWI.42") == []
    assert found(dir, "(") != []
  end

  test "a row and an id give the whole message in pages", %{dir: dir} do
    by_id = pages(%{"id" => "c1"}, dir, 0)
    assert by_id == pages(%{"row" => 2}, dir, 0)
    assert length(by_id) > 1

    text = Enum.join(by_id)
    assert String.ends_with?(text, "\n" <> @long)
    assert text =~ ~s(read {"path":"config/début.toml"})

    assert {:ok, %{"row" => 0, "text" => "The launch code is KIWI-42 (naïve)."}} =
             History.run(%{"id" => "u1"}, dir)
  end

  # Each answer holds the whole journal in memory, so they must not pile up.
  test "calls for one session are answered one at a time", %{dir: dir} do
    lock = {{History, dir}, self()}
    true = :global.set_lock(lock, [node()])
    search = Task.async(fn -> History.run(%{"row" => 0}, dir) end)

    assert Task.yield(search, 200) == nil
    # What is refused reads nothing, so it does not wait.
    assert {:error, _message} = History.run(%{}, dir)

    true = :global.del_lock(lock, [node()])
    assert {:ok, %{"row" => 0}} = Task.await(search, 30_000)
  end

  test "a declared history_search may differ from the host's only in its decision", %{dir: dir} do
    # A core that is never asked anything: the host is only started.
    opts = fn tool ->
      [
        name: :"history#{System.unique_integer([:positive])}",
        root: Path.join(dir, "root"),
        core: {System.find_executable("sh"), []},
        provider: {Unused, []},
        executor: {Unused, []},
        tools: [tool]
      ]
    end

    own = History.declaration()

    for window <- [nil, 4_000],
        tool <- [
          %{"name" => "history_search", "class" => "read", "decision" => "allow"},
          %{own | "class" => "external"},
          %{own | "description" => "Searches the shell history."},
          Map.put(own, "interruptible", true)
        ] do
      assert_raise ArgumentError, ~r/history_search is the host's own tool/, fn ->
        Host.start_link([window: window] ++ opts.(tool))
      end
    end

    for window <- [nil, 4_000] do
      asks = %{own | "decision" => "ask"}
      assert {:ok, host} = Host.start_link([window: window] ++ opts.(asks))
      Supervisor.stop(host)
    end
  end

  test "arguments that cannot be answered are refused", %{dir: dir} do
    for args <- [
          "kiwi",
          %{},
          %{"query" => ""},
          %{"query" => String.duplicate("a", 257)},
          %{"query" => <<255>>},
          %{"query" => 42},
          %{"query" => "a", "row" => 0},
          %{"row" => -1},
          %{"row" => "0"},
          %{"row" => 99},
          %{"id" => "nothing"},
          %{"id" => ["u1"]},
          %{"row" => 0, "offset" => -1},
          %{"row" => 0, "offset" => 1_000_000}
        ] do
      assert {:error, message} = History.run(args, dir), inspect(args)
      assert is_binary(message)
    end
  end
end
