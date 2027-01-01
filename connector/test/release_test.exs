# Origin: wanda
defmodule Wanda.BridgeReleaseTest do
  @moduledoc """
  The bridge as it is installed: unpacked from its release, started by its launcher and asked over
  its socket. Its `work` runs in a guest of a stand-in Nomad, whose attachment runs the release's
  executor on the test's tree.
  """
  use ExUnit.Case, async: false

  alias Wanda.FakeNomad

  @moduletag timeout: 280_000

  setup do
    # A socket's path is short by the operating system's rule, shorter than a test's own directory.
    short = "/tmp/wanda-#{System.pid()}-#{System.unique_integer([:positive])}"
    base = Path.join(System.get_env("TEST_TMPDIR", System.tmp_dir!()), "release")
    release = Path.join(base, "release")
    tree = Path.join(base, "tree")
    Enum.each([short, release, tree], &File.mkdir_p!/1)
    on_exit(fn -> Enum.each([short, base], &File.rm_rf!/1) end)

    # Erlang's own reader, so that the test needs no tar of the host's.
    archive = String.to_charlist(Path.expand("connector/wanda-bridge.tar.gz"))
    :ok = :erl_tar.extract(archive, [:compressed, cwd: String.to_charlist(release)])
    otp = Path.join(release, "otp")
    {_, 0} = System.cmd(Path.join(otp, "Install"), ["-minimal", otp], cd: otp)
    File.write!(Path.join(tree, "a"), "one\n")

    nomad = Path.join(base, "nomad")
    File.mkdir_p!(nomad)
    token = "secret-#{System.unique_integer([:positive])}"

    {address, _state, tls} =
      FakeNomad.start(nomad, token,
        namespace: "wanda-connector",
        job: "wanda-connector",
        tls: true
      )

    executor = Path.join(release, "guest/wanda-executor")

    guest = %{
      "WANDA_NOMAD_ADDR" => address,
      "WANDA_NOMAD_TOKEN" => token,
      "WANDA_NOMAD_CACERT" => tls.cacert,
      "WANDA_NOMAD_CLIENT_CERT" => tls.cert,
      "WANDA_NOMAD_CLIENT_KEY" => tls.key,
      "WANDA_BRIDGE_NOMAD" => FakeNomad.cli(nomad, executor, root: tree)
    }

    %{
      release: release,
      tree: tree,
      short: short,
      socket: Path.join(short, "bridge.sock"),
      guest: guest
    }
  end

  defp launch(context, access, guest) do
    env =
      Map.merge(guest, %{
        "WANDA_BRIDGE_TREE" => context.tree,
        "WANDA_BRIDGE_STATE" => Path.join(context.short, "state"),
        "WANDA_BRIDGE_SOCKET" => context.socket,
        "WANDA_BRIDGE_ACCESS" => access,
        "HOME" => context.short
      })

    port =
      Port.open({:spawn_executable, Path.join(context.release, "bin/wanda-bridge")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        env: for({name, value} <- env, do: {to_charlist(name), to_charlist(value)})
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-KILL", "#{pid}"], stderr_to_stdout: true) end)
    %{port: port, pid: pid}
  end

  defp connect(path, tries \\ 6_000) do
    case :gen_tcp.connect({:local, path}, 0, [:binary, packet: 4, active: false]) do
      {:ok, socket} ->
        socket

      {:error, _not_yet} when tries > 0 ->
        Process.sleep(10)
        connect(path, tries - 1)

      {:error, reason} ->
        flunk("the bridge did not listen: #{inspect(reason)}")
    end
  end

  defp ask(socket, message), do: :ok = :gen_tcp.send(socket, JSON.encode!(message))

  defp answer(socket) do
    assert {:ok, frame} = :gen_tcp.recv(socket, 0, 60_000)
    JSON.decode!(frame)
  end

  test "it says what it has, runs calls, and takes a cancel", context do
    launch(context, "work", context.guest)
    socket = connect(context.socket)

    assert %{"type" => "ready", "v" => 2, "access" => "work", "tools" => tools} = answer(socket)
    assert %{"name" => "read", "class" => "read", "parameters" => %{}} = hd(tools)
    assert File.stat!(context.socket).mode |> Bitwise.band(0o777) == 0o660

    ask(socket, %{id: 1, op: "call", name: "read", args: %{path: "a"}})
    assert %{"id" => 1, "ok" => true, "content" => %{"content" => "1:one\n"}} = answer(socket)

    ask(socket, %{id: 2, op: "call", name: "shell", args: %{command: "touch began; sleep 60"}})
    wait_for(Path.join(context.tree, "began"))
    ask(socket, %{id: 3, op: "status"})
    assert %{"id" => 3, "content" => %{"running" => "shell"}} = answer(socket)
    ask(socket, %{id: 4, op: "cancel", target: 2})
    assert %{"id" => 4, "ok" => true} = answer(socket)
    assert %{"id" => 2, "ok" => false} = answer(socket)

    # A cancel that follows its call at once is not lost, also while another call runs.
    ask(socket, %{id: 6, op: "call", name: "shell", args: %{command: "sleep 60"}})
    ask(socket, %{id: 7, op: "call", name: "shell", args: %{command: "touch never"}})
    ask(socket, %{id: 8, op: "cancel", target: 7})
    ask(socket, %{id: 9, op: "cancel", target: 6})
    answers = for _ <- 1..4, do: answer(socket)
    assert Enum.sort(Enum.map(answers, & &1["id"])) == [6, 7, 8, 9]
    assert %{"ok" => false} = Enum.find(answers, &(&1["id"] == 7))
    refute File.exists?(Path.join(context.tree, "never"))

    ask(socket, %{id: 5, op: "nothing"})
    assert %{"id" => 5, "ok" => false} = answer(socket)
  end

  test "a connection that closes takes its calls with it", context do
    launch(context, "work", context.guest)
    first = connect(context.socket)
    assert %{"type" => "ready"} = answer(first)

    command = "echo $$ > pid; sleep 60"
    ask(first, %{id: 1, op: "call", name: "shell", args: %{command: command}})
    shell = Path.join(context.tree, "pid") |> wait_for() |> String.trim()
    :ok = :gen_tcp.close(first)
    wait_until(fn -> not alive?(shell) end)

    second = connect(context.socket)
    assert %{"type" => "ready"} = answer(second)
    ask(second, %{id: 1, op: "call", name: "shell", args: %{command: "echo back"}})
    assert %{"ok" => true, "content" => %{"stdout" => "back\n"}} = answer(second)
  end

  test "a call with a call id outlives its connection, and runs once", context do
    launch(context, "work", context.guest)
    first = connect(context.socket)
    assert %{"type" => "ready"} = answer(first)

    command =
      "echo run >> runs; echo $$ > pid; while [ ! -e go ]; do sleep 0.05; done; echo done"

    call = %{id: 1, op: "call", name: "shell", args: %{command: command}, call_id: "dropped-1"}
    ask(first, call)
    wait_for(Path.join(context.tree, "pid"))
    :ok = :gen_tcp.close(first)

    second = connect(context.socket)
    assert %{"type" => "ready"} = answer(second)
    ask(second, call)
    ask(second, %{id: 2, op: "status"})
    assert %{"id" => 2, "content" => %{"running" => "shell"}} = answer(second)
    File.write!(Path.join(context.tree, "go"), "")

    assert %{"id" => 1, "ok" => true, "content" => %{"stdout" => "done\n"}} = answer(second)
    assert File.read!(Path.join(context.tree, "runs")) == "run\n"
  end

  test "a bridge that was killed starts again, and does not run its call again", context do
    first = launch(context, "work", context.guest)
    socket = connect(context.socket)
    assert %{"type" => "ready"} = answer(socket)

    command = "echo run >> runs; echo $$ > pid; sleep 60"
    call = %{id: 1, op: "call", name: "shell", args: %{command: command}, call_id: "killed-1"}
    ask(socket, call)
    shell = Path.join(context.tree, "pid") |> wait_for() |> String.trim()
    {_, 0} = System.cmd("kill", ["-KILL", "#{first.pid}"])
    %{port: port} = first
    assert_receive {^port, {:exit_status, _status}}, 60_000
    wait_until(fn -> not alive?(shell) end)

    # The socket that the killed bridge left behind is taken over.
    launch(context, "work", context.guest)
    socket = connect(context.socket)
    assert %{"type" => "ready"} = answer(socket)
    # Sent again, it says that it was interrupted.
    ask(socket, call)
    assert %{"id" => 1, "ok" => false, "status" => status} = answer(socket)
    assert status in ["may_have_had_effects", "unknown"]

    ask(socket, %{id: 2, op: "call", name: "shell", args: %{command: "cat runs"}})
    assert %{"id" => 2, "ok" => true, "content" => %{"stdout" => "run\n"}} = answer(socket)
  end

  test "it does not start on settings that it cannot trust", context do
    %{port: port} = launch(context, "everything", context.guest)
    assert_receive {^port, {:data, message}}, 60_000
    assert message =~ "WANDA_BRIDGE_ACCESS"
    assert_receive {^port, {:exit_status, 1}}, 60_000
    refute File.exists?(context.socket)
  end

  test "work does not start without the settings of its guest", context do
    %{port: port} = launch(context, "work", %{})
    assert_receive {^port, {:data, message}}, 60_000
    assert message =~ "WANDA_NOMAD_TOKEN is not set"
    assert_receive {^port, {:exit_status, 1}}, 60_000
    refute File.exists?(context.socket)
  end

  defp alive?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> not String.contains?(stat, ") Z ")
      {:error, _gone} -> false
    end
  end

  defp wait_for(path) do
    wait_until(fn -> match?({:ok, text} when text != "", File.read(path)) or began?(path) end)

    case File.read(path) do
      {:ok, text} -> text
      {:error, _gone} -> ""
    end
  end

  defp began?(path), do: Path.basename(path) == "began" and File.exists?(path)

  defp wait_until(check, tries \\ 6_000) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("it did not happen")

      true ->
        Process.sleep(10)
        wait_until(check, tries - 1)
    end
  end
end
