# Origin: wanda
defmodule Wanda.BridgeTest do
  @moduledoc """
  The tools as a model outside drives them: through the bridge, the host, the real core and the
  guest executor.
  """
  use ExUnit.Case, async: true

  alias Wanda.{Bridge, Core, FakeNomad, Guests, Host}
  alias Wanda.Bridge.Main

  @moduletag timeout: 280_000
  @moduletag :capture_log

  setup do
    base =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "bridge-#{System.unique_integer([:positive])}"
      )

    tree = Path.join(base, "tree")
    File.mkdir_p!(tree)
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base, tree: tree, state: Path.join(base, "state")}
  end

  defp bridge(context, access, opts \\ []) do
    name = :"bridge#{System.unique_integer([:positive])}"

    # A bridge with guests has no executor of its own.
    opts =
      if opts[:guests],
        do: opts,
        else: [executor: Path.expand("guest/wanda-executor")] ++ opts

    start_supervised!(
      {Bridge,
       [
         name: name,
         state: context.state,
         tree: context.tree,
         core: Core.command(Path.expand("core/main/wanda_core")),
         access: access
       ] ++ opts},
      id: name
    )

    name
  end

  # The guests of a `:work` bridge, from a Nomad that stands in: its guest has the tree at /work.
  defp guests(context) do
    dir = Path.join(context.base, "nomad")
    File.mkdir_p!(dir)
    token = "secret-#{System.unique_integer([:positive])}"
    names = [namespace: "wanda-connector", job: "wanda-connector"]
    {address, nomad} = FakeNomad.start(dir, token, names)
    cli = FakeNomad.cli(dir, Path.expand("guest/wanda-executor"), root: context.tree)

    options = [
      nomad: [address: address, token: token, plaintext: true] ++ names,
      kernel: "linux",
      cli: cli,
      work: "/work"
    ]

    %{options: options, nomad: nomad, calls: Path.join(dir, "calls")}
  end

  defp dispatched(guests), do: Agent.get(guests.nomad, & &1.dispatched)

  defp call(bridge, name, args), do: Bridge.call(bridge, make_ref(), name, args)
  defp shell(bridge, command), do: call(bridge, "shell", %{"command" => command})
  defp put(context, path, data), do: File.write!(Path.join(context.tree, path), data)
  defp exists?(context, path), do: File.exists?(Path.join(context.tree, path))

  defp eventually(check, tries \\ 3_000) do
    cond do
      check.() ->
        true

      tries == 0 ->
        flunk("it did not happen")

      true ->
        Process.sleep(10)
        eventually(check, tries - 1)
    end
  end

  test "each access has its own tools, and no others run", context do
    assert Enum.map(Bridge.tools(:read), & &1["name"]) == ~w(read list search)
    assert Enum.map(Bridge.tools(:edit), & &1["name"]) == ~w(read list search edit write)
    assert "shell" in Enum.map(Bridge.tools(:work), & &1["name"])

    put(context, "a", "one\ntwo\n")
    read = bridge(context, :read)

    assert %{"ok" => true, "status" => "ok", "content" => %{"content" => "1:one\n2:two\n"}} =
             call(read, "read", %{"path" => "a"})

    for {name, args} <- [{"shell", %{"command" => "touch x"}}, {"write", %{"path" => "x"}}] do
      assert %{
               "ok" => false,
               "status" => "not_executed",
               "content" => "there is no such tool here"
             } =
               call(read, name, args)
    end

    refute exists?(context, "x")
  end

  test "a change needs the lines to have been read, also after a restart", context do
    put(context, "a", "one\ntwo\n")
    first = bridge(context, :edit)
    edit = %{"path" => "a", "old" => "two", "new" => "2"}

    assert %{"ok" => false, "content" => "read the file before changing it"} =
             call(first, "edit", edit)

    assert %{"ok" => true} = call(first, "read", %{"path" => "a"})
    stop_supervised!(first)

    second = bridge(context, :edit)
    assert %{"ok" => true} = call(second, "edit", edit)
    assert File.read!(Path.join(context.tree, "a")) == "one\n2\n"
    assert %{"session" => "bridge-1"} = Bridge.status(second)
  end

  test "work runs commands and jobs, and says how they ended", context do
    bridge = bridge(context, :work)

    assert %{"ok" => true, "content" => %{"stdout" => "hi\n", "exit_code" => 0}} =
             shell(bridge, "echo hi")

    assert %{"ok" => false, "status" => "failed", "content" => %{"exit_code" => 3}} =
             shell(bridge, "exit 3")

    assert %{"ok" => true, "content" => %{"job" => job}} =
             call(bridge, "job_start", %{"command" => "echo from-job"})

    assert %{"ok" => true, "content" => content} =
             call(bridge, "job_wait", %{"job" => job, "timeout_ms" => 60_000_000})

    assert inspect(content) =~ "from-job"
  end

  test "with guests, commands and file tools work on the tree from one guest", context do
    put(context, "a", "one\n")
    guests = guests(context)
    bridge = bridge(context, :work, guests: guests.options)

    assert %{"ok" => true, "content" => %{"stdout" => "one\n"}} = shell(bridge, "cat a")

    assert %{"ok" => true, "content" => %{"content" => "1:one\n"}} =
             call(bridge, "read", %{"path" => "a"})

    assert %{"ok" => true} = call(bridge, "write", %{"path" => "b", "content" => "two\n"})
    assert File.read!(Path.join(context.tree, "b")) == "two\n"

    assert %{"ok" => true, "content" => %{"job" => job}} =
             call(bridge, "job_start", %{"command" => "cat b"})

    assert %{"ok" => true, "content" => content} = call(bridge, "job_wait", %{"job" => job})
    assert inspect(content) =~ "two"

    assert [%{meta: meta}] = dispatched(guests)
    assert meta == %{"kernel" => "linux", "session" => Guests.key("bridge")}

    assert [attachment] = guests.calls |> File.read!() |> String.split("\n", trim: true)
    assert attachment =~ "alloc exec -namespace wanda-connector -i -t=false -e none -task guest"
    assert attachment =~ "wanda-executor --token-frame --sole --root /work"
  end

  test "with guests, nothing runs when there is no guest to run it in", context do
    guests = guests(context)
    options = put_in(guests.options, [:nomad, :token], "wrong")
    bridge = bridge(context, :work, guests: options)

    for {name, args} <- [
          {"shell", %{"command" => "touch x"}},
          {"write", %{"path" => "x", "content" => "x\n"}}
        ] do
      assert %{"ok" => false, "content" => content} = call(bridge, name, args)
      assert content =~ "403"
    end

    refute exists?(context, "x")
  end

  test "with guests, one guest and its jobs outlast a change of session", context do
    guests = guests(context)
    bridge = bridge(context, :work, guests: guests.options, rotate_at_bytes: 1)

    assert %{"content" => %{"job" => job}} =
             call(bridge, "job_start", %{"command" => "echo kept"})

    for _ <- 1..3, do: assert(%{"ok" => true} = shell(bridge, "true"))

    assert %{"ok" => true, "content" => content} = call(bridge, "job_wait", %{"job" => job})
    assert inspect(content) =~ "kept"
    refute Bridge.status(bridge)["session"] == "bridge-1"
    assert [_only] = dispatched(guests)
    assert [_one_attachment] = guests.calls |> File.read!() |> String.split("\n", trim: true)
  end

  test "the operator's policy narrows the tools, and one that cannot be read denies", context do
    policy = Path.join(context.base, "policy.json")
    File.write!(policy, ~s({"tools": {"shell": "deny", "write": "ask"}}))
    bridge = bridge(context, :work, policy: policy)

    # There is no approver, so what asks is refused.
    for {name, args} <- [
          {"shell", %{"command" => "touch x"}},
          {"write", %{"path" => "x", "content" => "x\n"}}
        ] do
      assert %{"ok" => false, "status" => "not_executed", "why" => "denied"} =
               call(bridge, name, args)
    end

    File.write!(policy, "not json")

    assert %{"ok" => false, "why" => "denied"} = call(bridge, "list", %{})
    refute exists?(context, "x")
  end

  test "a cancel stops the call that runs, and one that waits is never run", context do
    bridge = bridge(context, :work)
    running = make_ref()
    waiting = make_ref()

    first =
      Task.async(fn ->
        Bridge.call(bridge, running, "shell", %{"command" => "touch started; sleep 60"})
      end)

    eventually(fn -> exists?(context, "started") end)

    second =
      Task.async(fn ->
        Bridge.call(bridge, waiting, "shell", %{"command" => "touch never"})
      end)

    eventually(fn -> Bridge.status(bridge)["waiting"] == 1 end)
    assert :ok = Bridge.cancel(bridge, waiting)

    assert %{"status" => "not_executed", "content" => "cancelled before it ran"} =
             Task.await(second)

    assert :ok = Bridge.cancel(bridge, running)
    assert %{"ok" => false, "status" => status} = Task.await(first, 60_000)
    assert status in ["may_have_had_effects", "unknown"]

    # The next call is taken as usual, and the cancelled one stays unrun.
    assert %{"ok" => true} = shell(bridge, "true")
    refute exists?(context, "never")
  end

  test "the sessions are for this user only", context do
    bridge(context, :read)
    assert File.stat!(context.state).mode |> Bitwise.band(0o777) == 0o700
  end

  test "no more calls wait than the bridge holds", context do
    put(context, "a", "one\n")
    bridge = bridge(context, :work)
    running = make_ref()

    first =
      Task.async(fn ->
        Bridge.call(bridge, running, "shell", %{"command" => "touch started; sleep 60"})
      end)

    eventually(fn -> exists?(context, "started") end)
    waiting = for _ <- 1..32, do: Task.async(fn -> call(bridge, "read", %{"path" => "a"}) end)
    eventually(fn -> Bridge.status(bridge)["waiting"] == 32 end)

    assert %{"status" => "not_executed", "content" => "too many calls are waiting"} =
             call(bridge, "read", %{"path" => "a"})

    assert :ok = Bridge.cancel(bridge, running)
    Task.await_many([first | waiting], 90_000)
  end

  test "the file tools change nothing in a Git folder, by its name or through a link", context do
    File.mkdir_p!(Path.join(context.tree, ".git"))
    File.ln_s!(".git", Path.join(context.tree, "g"))
    bridge = bridge(context, :edit)

    for path <- [".git/config", "./.git/config", "g/config"] do
      assert %{"ok" => false, "content" => content} =
               call(bridge, "write", %{"path" => path, "content" => "x"})

      assert content =~ ".git"
    end

    refute exists?(context, ".git/config")
    assert %{"ok" => true} = call(bridge, "write", %{"path" => "a", "content" => "x"})

    # A write through another hard link leaves what Git reads as it was.
    put(context, ".git/hook", "old\n")
    File.ln!(Path.join(context.tree, ".git/hook"), Path.join(context.tree, "h"))
    assert %{"ok" => true} = call(bridge, "read", %{"path" => "h"})
    assert %{"ok" => true} = call(bridge, "write", %{"path" => "h", "content" => "new\n"})
    assert File.read!(Path.join(context.tree, "h")) == "new\n"
    assert File.read!(Path.join(context.tree, ".git/hook")) == "old\n"
  end

  test "a call whose caller has gone is stopped, and one that waits is not run", context do
    bridge = bridge(context, :work)
    first = spawn(fn -> shell(bridge, "touch started; sleep 60") end)
    eventually(fn -> exists?(context, "started") end)
    second = spawn(fn -> shell(bridge, "touch never") end)
    eventually(fn -> Bridge.status(bridge)["waiting"] == 1 end)

    Process.exit(second, :kill)
    eventually(fn -> Bridge.status(bridge)["waiting"] == 0 end)
    Process.exit(first, :kill)
    eventually(fn -> Bridge.status(bridge)["running"] == nil end)

    assert %{"ok" => true} = shell(bridge, "true")
    refute exists?(context, "never")
  end

  test "a server that stops takes its connections with it", context do
    bridge = bridge(context, :read)
    path = "/tmp/wanda-stop-#{System.pid()}-#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm(path) end)

    start_supervised!({Bridge.Server, bridge: bridge, access: :read, path: path})
    {:ok, client} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: 4, active: false])
    assert {:ok, _hello} = :gen_tcp.recv(client, 0, 5_000)
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o660
    refute File.exists?(path <> ".new")

    :ok = stop_supervised!(Bridge.Server)
    assert {:error, :closed} = :gen_tcp.recv(client, 0, 5_000)
  end

  test "an input that nobody waits for is not run", context do
    bridge = bridge(context, :work)
    host = Module.concat(bridge, "Host")
    :ok = Host.subscribe(host, "bridge-1")

    :ok =
      Host.input(host, "bridge-1", %{
        id: "left-behind",
        lane: :steering,
        source: :operator,
        content: %{"call" => %{"name" => "shell", "args" => %{"command" => "touch never"}}}
      })

    assert_receive {:wanda, "bridge-1", {:turn_ended, "text_response"}}, 60_000
    refute exists?(context, "never")
    assert %{"ok" => true} = shell(bridge, "true")
  end

  test "a command ends before its caller stops waiting, and a late one is not begun", context do
    # The command is ended a tenth of the wait ahead of it, which a busy machine needs to be a
    # second or more.
    bridge = bridge(context, :work, call_timeout_ms: 12_000)

    first =
      Task.async(fn -> shell(bridge, "touch started; sleep 60") end)

    eventually(fn -> exists?(context, "started") end)
    second = Task.async(fn -> shell(bridge, "touch never") end)

    assert %{"ok" => false, "content" => %{"timed_out" => true}} = Task.await(first, 60_000)

    assert %{"status" => "not_executed", "content" => "not run: Wanda was busy" <> _} =
             Task.await(second, 60_000)

    refute exists?(context, "never")
    assert %{"ok" => true, "content" => %{"stdout" => "on\n"}} = shell(bridge, "echo on")
  end

  test "what a result shows is what the reader is given", context do
    line = String.duplicate("x", 200)
    put(context, "big", String.duplicate(line <> "\n", 2_000))
    bridge = bridge(context, :work)

    assert %{"ok" => true, "content" => content} = call(bridge, "read", %{"path" => "big"})
    assert byte_size(content["content"]) <= 65_536
    [[1, last]] = content["shown"]
    assert last < 2_000

    # A line past what was shown cannot be changed, though the file was asked for whole.
    edit = %{
      "path" => "big",
      "tag" => content["tag"],
      "edits" => [%{"from" => last + 1, "to" => last + 1, "lines" => []}]
    }

    assert %{"ok" => false, "content" => "line " <> _} = call(bridge, "edit", edit)

    assert %{"content" => %{"stdout" => stdout, "truncated" => true}} =
             shell(bridge, "head -c 100000 /dev/zero | tr '\\0' a; echo end")

    assert byte_size(stdout) <= 61_440 and stdout =~ "[... cut ...]" and stdout =~ "end\n"
  end

  test "a session that cannot be started is left, and jobs outlast a change of session",
       context do
    # A file where the session's directory should be: it can never start.
    File.mkdir_p!(context.state)
    File.write!(Path.join(context.state, "bridge-1"), "")
    bridge = bridge(context, :work)

    eventually(fn -> match?(%{"ok" => true}, shell(bridge, "true")) end, 200)
    assert %{"session" => "bridge-" <> number} = Bridge.status(bridge)
    assert String.to_integer(number) > 1
  end

  test "jobs belong to the bridge, and only the newest journals are kept", context do
    bridge = bridge(context, :work, rotate_at_bytes: 1)

    assert %{"content" => %{"job" => job}} =
             call(bridge, "job_start", %{"command" => "echo kept"})

    for _ <- 1..6, do: assert(%{"ok" => true} = call(bridge, "list", %{}))

    assert %{"ok" => true, "content" => content} = call(bridge, "job_wait", %{"job" => job})
    assert inspect(content) =~ "kept"
    assert length(File.ls!(context.state)) <= 4
  end

  test "a full session is left for a new one, and the caller is told", context do
    put(context, "a", "one\n")
    bridge = bridge(context, :read, rotate_at_bytes: 1)

    first = call(bridge, "read", %{"path" => "a"})
    refute Map.has_key?(first, "notice")

    assert %{"ok" => true, "notice" => "A new Wanda session started" <> _} =
             call(bridge, "read", %{"path" => "a"})

    assert %{"session" => "bridge-2"} = Bridge.status(bridge)
  end

  test "arguments that no session would take are refused at the door", context do
    bridge = bridge(context, :edit)

    assert %{"ok" => false, "content" => "the arguments are too large"} =
             call(bridge, "write", %{"path" => "x", "content" => String.duplicate("a", 600_000)})

    assert %{"ok" => false, "content" => "the arguments are not an object"} =
             call(bridge, "read", "a")

    assert %{"ok" => false, "content" => "the arguments have no JSON form"} =
             call(bridge, "read", %{"path" => self()})

    refute exists?(context, "x")
  end

  test "a socket that is handed over is served, and left in place", context do
    bridge = bridge(context, :read)
    # A socket's path is short by the operating system's rule.
    path = "/tmp/wanda-fd-#{System.pid()}-#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm(path) end)

    # One that listens already, as systemd's does. The process that made it lives on, so that only
    # the server ever closes it.
    test = self()

    spawn(fn ->
      {:ok, made} = :socket.open(:local, :stream)
      :ok = :socket.bind(made, %{family: :local, path: path})
      :ok = :socket.listen(made)
      {:ok, fd} = :socket.getopt(made, {:otp, :fd})
      send(test, {:fd, fd})
      Process.sleep(:infinity)
    end)

    assert_receive {:fd, fd}, 5_000

    start_supervised!({Bridge.Server, bridge: bridge, access: :read, fd: fd})
    {:ok, client} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: 4, active: false])
    assert {:ok, frame} = :gen_tcp.recv(client, 0, 5_000)
    assert %{"type" => "ready", "access" => "read"} = JSON.decode!(frame)

    :ok = stop_supervised!(Bridge.Server)
    assert File.exists?(path)
  end

  test "a bridge does not start with what governs it inside the work tree", context do
    env = %{
      "WANDA_BRIDGE_TREE" => context.tree,
      "WANDA_BRIDGE_STATE" => context.state,
      "WANDA_BRIDGE_SOCKET" => Path.join(context.base, "s"),
      "WANDA_BRIDGE_CORE" => "/core",
      "WANDA_BRIDGE_EXECUTOR" => "/executor"
    }

    assert {:ok, config} = Main.config(env)
    assert config[:access] == :read and config[:policy] == nil

    # A socket that systemd hands over is taken in place of a path, when it is meant for this system.
    handed =
      env
      |> Map.delete("WANDA_BRIDGE_SOCKET")
      |> Map.merge(%{"LISTEN_FDS" => "1", "LISTEN_PID" => System.pid()})

    assert {:ok, config} = Main.config(handed)
    assert config[:fd] == 3 and config[:path] == nil

    assert {:error, "WANDA_BRIDGE_SOCKET is not set"} =
             Main.config(%{handed | "LISTEN_PID" => "1"})

    link = Path.join(context.base, "link")
    File.ln_s!(context.tree, link)

    for {name, value} <- [
          {"WANDA_BRIDGE_STATE", Path.join(context.tree, "state")},
          {"WANDA_BRIDGE_STATE", Path.join(link, "state")},
          {"WANDA_BRIDGE_STATE", context.base},
          {"WANDA_BRIDGE_POLICY", Path.join(context.tree, "policy.json")},
          {"WANDA_BRIDGE_SOCKET", Path.join(context.tree, "s")},
          {"WANDA_BRIDGE_CORE", Path.join(context.tree, "core")},
          {"WANDA_BRIDGE_EXECUTOR", Path.join(context.tree, "executor")},
          {"WANDA_BRIDGE_ACCESS", "all"},
          {"WANDA_BRIDGE_TREE", "tree"},
          {"WANDA_BRIDGE_TREE", ""}
        ] do
      assert {:error, message} = Main.config(Map.put(env, name, value))
      assert message =~ "WANDA_BRIDGE"
    end
  end
end
