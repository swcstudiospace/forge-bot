# Origin: wanda
defmodule Wanda.RecoveryTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Wanda.Host.Config
  alias Wanda.{Journal, Lease, Recovery}

  setup_all do
    {:ok, _started} = Application.ensure_all_started(:logger)
    :ok
  end

  setup do
    root =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "recovery-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    # A supervisor that has room for no session, so that every start fails.
    sessions = start_supervised!({DynamicSupervisor, max_children: 0})

    config = %Config{
      name: :recovery_test,
      root: root,
      core: {"unused", []},
      provider: {:unused, nil},
      executor: {:unused, nil},
      registry: :unused,
      events: :unused,
      sessions: sessions,
      recover_every_ms: 0,
      recover_within_ms: 60_000
    }

    %{root: root, config: config}
  end

  # A journal with an accepted input, which is work to take up.
  defp interrupted(root, session) do
    dir = Path.join(root, session)
    {:ok, lease} = Lease.acquire(dir)
    {:ok, journal, _commits} = Journal.open(dir, lease)

    input = %{
      "kind" => "accepted",
      "id" => "one",
      "lane" => "follow_up",
      "source" => "operator",
      "content" => "go"
    }

    {:ok, journal, _commit} = Journal.commit(journal, [input])
    Journal.close(journal)
    Lease.release(lease)
  end

  test "a session that does not start does not keep the others from it", context do
    interrupted(context.root, "first")
    interrupted(context.root, "second")

    log = capture_log(fn -> assert Recovery.run(context.config) == :ok end)

    assert log =~ "session first is not taken up: it did not start"
    assert log =~ "session second is not taken up: it did not start"
  end

  test "what is not a session is left alone", context do
    interrupted(context.root, "not.a.session")
    File.write!(Path.join(context.root, "stray"), "")
    File.mkdir_p!(Journal.path(Path.join(context.root, "unreadable")))
    interrupted(context.root, "sound")

    log = capture_log(fn -> assert Recovery.run(context.config) == :ok end)

    refute log =~ "not.a.session"
    assert log =~ "session unreadable is not taken up: its journal is"
    assert log =~ "session sound is not taken up: it did not start"
  end

  test "a root that cannot be read starts nothing", context do
    config = %{context.config | root: Path.join(context.root, "gone")}

    log = capture_log(fn -> assert Recovery.run(config) == :ok end)

    assert log =~ "no session is taken up"
  end
end
