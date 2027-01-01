# Origin: wanda
defmodule Wanda.GuestTest do
  @moduledoc "The guest's tools, against the real executor."
  use ExUnit.Case, async: true

  alias Wanda.Executor.Guest, as: Tools
  alias Wanda.Guest

  setup do
    base =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "guest-#{System.unique_integer([:positive])}"
      )

    tree = Path.join(base, "tree")
    File.mkdir_p!(tree)
    File.write!(Path.join(base, "secret"), "outside")
    on_exit(fn -> File.rm_rf!(base) end)

    executor = Path.expand("guest/wanda-executor")
    guest = start_supervised!({Guest, executor: executor, root: tree}, restart: :temporary)
    %{base: base, tree: tree, guest: guest}
  end

  defp run(context, name, args) do
    test = self()

    emit = fn output ->
      send(test, {:output, output})
      :ok
    end

    Tools.run(%{id: "c1", name: name, args: args}, emit, guest: context.guest)
  end

  # The standard output that subscribers have been told of so far.
  defp told(text \\ "") do
    receive do
      {:output, {"stdout", data}} -> told(text <> data)
    after
      0 -> text
    end
  end

  defp eventually(check, tries \\ 1_000) do
    cond do
      result = check.() ->
        result

      tries == 0 ->
        flunk("it did not happen")

      true ->
        Process.sleep(10)
        eventually(check, tries - 1)
    end
  end

  # A process that is dead but not yet reaped has ended.
  defp running?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> not String.contains?(stat, ") Z ")
      {:error, _gone} -> false
    end
  end

  defp written_pid(path) do
    eventually(fn ->
      case File.read(path) do
        {:ok, text} -> String.ends_with?(text, "\n") && String.trim(text)
        {:error, _not_yet} -> false
      end
    end)
  end

  test "a file is made and read, and a read is cut at whole lines", context do
    assert {:ok, %{"path" => "a/b.txt", "total_lines" => 1, "shown" => [[1, 1]]}} =
             run(context, "edit", %{"path" => "a/b.txt", "old" => "", "new" => "one two one"})

    assert {:error, "conflict: " <> _} =
             run(context, "edit", %{"path" => "a/b.txt", "old" => "", "new" => "over"})

    assert {:ok, %{"content" => "1:one two one\n", "truncated" => false}} =
             run(context, "read", %{"path" => "a/b.txt"})

    line = String.duplicate("é", 500) <> "\n"
    File.write!(Path.join(context.tree, "long"), String.duplicate(line, 1_000))

    assert {:ok, %{"total_lines" => 1_000, "truncated" => true, "shown" => [[1, last]]}} =
             run(context, "read", %{"path" => "long"})

    assert last == div(262_144, byte_size(line))

    File.write!(Path.join(context.tree, "bytes"), <<0, 159, 146, 150>>)
    assert run(context, "read", %{"path" => "bytes"}) == {:error, "the file is not text"}
  end

  test "no tool reads or writes outside the work tree", context do
    File.ln_s!(context.base, Path.join(context.tree, "up"))
    File.ln_s!("../secret", Path.join(context.tree, "file"))

    for path <- ["../secret", Path.join(context.base, "secret"), "up/secret", "file"] do
      assert {:error, "outside_tree: " <> _} = run(context, "read", %{"path" => path})

      assert {:error, _refused} =
               run(context, "edit", %{"path" => path, "old" => "outside", "new" => "in"})
    end

    assert {:error, "outside_tree: " <> _} =
             run(context, "edit", %{"path" => "up/new", "old" => "", "new" => "x"})

    assert {:error, %{"error" => "outside_tree: " <> _}} =
             run(context, "shell", %{"command" => "true", "cwd" => "up"})

    assert File.read!(Path.join(context.base, "secret")) == "outside"
    refute File.exists?(Path.join(context.base, "new"))
  end

  test "a command's output arrives while it runs, and its end is in the result", context do
    test = self()

    task =
      Task.async(fn ->
        emit = fn output ->
          send(test, {:output, output})
          :ok
        end

        command = "echo ready; while [ ! -e go ]; do sleep 0.01; done; echo done; echo no >&2"
        call = %{id: "c1", name: "shell", args: %{"command" => command}}
        Tools.run(call, emit, guest: context.guest)
      end)

    assert_receive {:output, {"stdout", "ready\n"}}, 20_000
    File.write!(Path.join(context.tree, "go"), "")

    assert {:ok, result} = Task.await(task, 20_000)

    assert %{"exit_code" => 0, "stdout" => "ready\ndone\n", "stderr" => "no\n"} = result
    assert %{"timed_out" => false, "killed" => false, "truncated" => false} = result
    assert_received {:output, {"stderr", "no\n"}}

    assert {:error, %{"exit_code" => 7}} = run(context, "shell", %{"command" => "exit 7"})

    assert {:error, %{"timed_out" => true}} =
             run(context, "shell", %{"command" => "sleep 100", "timeout_ms" => 100})

    assert {:ok, %{"stdout" => "�x"}} =
             run(context, "shell", %{"command" => "printf '\\377x'"})
  end

  test "a caller that dies takes its command with it", context do
    command = "echo $$ > pid; exec sleep 100"
    {caller, monitor} = spawn_monitor(fn -> run(context, "shell", %{"command" => command}) end)
    pid = written_pid(Path.join(context.tree, "pid"))

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    eventually(fn -> not running?(pid) end)
    assert {:ok, _} = run(context, "shell", %{"command" => "true"})
  end

  test "a job started for a caller that has gone is ended", context do
    command = "echo $$ > pid; exec sleep 100"
    fields = %{"argv" => ["/bin/sh", "-c", command]}

    # The caller is gone before its request reaches the guest, so nobody can learn the job's id.
    :sys.suspend(context.guest)
    {caller, monitor} = spawn_monitor(fn -> Guest.request(context.guest, "job_start", fields) end)

    eventually(fn ->
      match?({:messages, [_ | _]}, Process.info(context.guest, :messages))
    end)

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    :sys.resume(context.guest)

    # Nothing is left of it, whether the kill came before the command started or after.
    assert {:ok, _} = run(context, "shell", %{"command" => "sleep 0.5"})

    case File.read(Path.join(context.tree, "pid")) do
      {:ok, pid} -> eventually(fn -> not running?(String.trim(pid)) end)
      {:error, :enoent} -> :ok
    end
  end

  test "a job whose caller gave up as it was answered is ended", context do
    command = "echo $$ > pid; exec sleep 100"
    fields = %{"argv" => ["/bin/sh", "-c", command], "owner" => "s1"}

    # What a caller does whose wait runs out just as the answer arrives.
    {:ok, id} = GenServer.call(context.guest, {:request, "job_start", fields})
    assert_receive {:wanda_guest, _guest, ^id, {:final, {:ok, _job}}}, 20_000
    pid = written_pid(Path.join(context.tree, "pid"))
    :ok = GenServer.call(context.guest, {:abandon, id})

    eventually(fn -> not running?(pid) end)
  end

  test "a character that a look cuts is told of once, whole", context do
    command = "printf 'a\\303'; while [ ! -e go ]; do sleep 0.01; done; printf '\\251\\n'"
    assert {:ok, %{"job" => job}} = run(context, "job_start", %{"command" => command})

    eventually(fn ->
      match?({:ok, %{"stdout" => "a"}}, run(context, "job_poll", %{"job" => job}))
    end)

    assert told() == "a"

    File.write!(Path.join(context.tree, "go"), "")
    call = %{id: "c2", name: "job_wait", args: %{"job" => job}, context: %{stdout: 1, stderr: 0}}
    test = self()

    emit = fn output ->
      send(test, {:output, output})
      :ok
    end

    assert {:ok, %{"stdout" => "é\n"}} = Tools.run(call, emit, guest: context.guest)
    assert told() == "é\n"
  end

  test "a job stays when its caller ends as it should, and goes when it does not", context do
    for {ending, stays} <- [normal: true, kill: false] do
      test = self()
      command = "echo $$ > #{ending}; exec sleep 100"
      fields = %{"argv" => ["/bin/sh", "-c", command], "owner" => "s1"}

      {caller, monitor} =
        spawn_monitor(fn ->
          send(test, {:started, Guest.request(context.guest, "job_start", fields)})

          receive do
            :normal -> :ok
          end
        end)

      assert_receive {:started, {:ok, %{"job" => job}}}, 20_000
      pid = written_pid(Path.join(context.tree, "#{ending}"))

      if ending == :normal, do: send(caller, :normal), else: Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, _reason}
      # The guest takes this after it has been told of the caller's end.
      _state = :sys.get_state(context.guest)

      if stays do
        mine = %{"job" => job, "owner" => "s1"}
        assert {:ok, %{"state" => "running"}} = Guest.request(context.guest, "job_wait", mine)
        assert {:ok, _} = Guest.request(context.guest, "job_kill", mine)
      else
        eventually(fn -> not running?(pid) end)
      end
    end
  end

  @tag :capture_log
  test "when the executor dies, its callers are told and the guest stops", context do
    {:os_pid, executor} = Port.info(:sys.get_state(context.guest).port, :os_pid)
    monitor = Process.monitor(context.guest)

    task =
      Task.async(fn -> run(context, "shell", %{"command" => "echo $$ > pid; exec sleep 100"}) end)

    pid = written_pid(Path.join(context.tree, "pid"))
    {_output, 0} = System.cmd("kill", ["-KILL", Integer.to_string(executor)])

    assert {:error, %{"error" => "unavailable: " <> _}} = Task.await(task, 20_000)
    assert_receive {:DOWN, ^monitor, :process, _pid, {:executor_exit, _status}}, 20_000
    assert {:error, "unavailable: " <> _} = run(context, "read", %{"path" => "a"})

    # A killed executor cannot end what it started; in a guest the machine does that.
    System.cmd("kill", ["-KILL", pid])
  end

  test "more calls at once than the executor runs all answer", context do
    File.write!(Path.join(context.tree, "a"), String.duplicate("x", 200_000))

    answers =
      1..128
      |> Task.async_stream(fn _ -> run(context, "read", %{"path" => "a"}) end,
        max_concurrency: 128,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, answer} -> answer end)

    assert Enum.all?(answers, &match?({:ok, %{"total_lines" => 1}}, &1))
  end

  # A stand-in executor: `recv` reads one frame and `send` writes one. It greets, unless told not
  # to, and then does `body`.
  defp fake(context, body, greeting \\ ~s(recv >/dev/null; send '{"type":"hello","v":1}')) do
    path = Path.join(context.base, "fake-#{System.unique_integer([:positive])}")

    File.write!(path, """
    #!/bin/sh
    export PATH=/usr/bin:/bin
    cd '#{context.base}'
    send() {
      n=$(printf %s "$1" | wc -c)
      printf "\\000\\000\\\\$(printf %03o $((n / 256)))\\\\$(printf %03o $((n % 256)))"
      printf %s "$1"
    }
    recv() {
      set -- $(head -c 4 | od -An -tu1)
      [ $# -eq 4 ] || exit 1
      head -c $(($1 * 16777216 + $2 * 65536 + $3 * 256 + $4))
    }
    recv >/dev/null # the token
    #{greeting}
    #{body}
    """)

    File.chmod!(path, 0o700)
    path
  end

  defp start_guest(context, executor, opts \\ []) do
    opts = [executor: executor, root: context.tree] ++ opts
    start_supervised({Guest, opts}, id: make_ref(), restart: :temporary)
  end

  test "a command cannot read the executor's token in its environment", context do
    command = "tr '\\0' '\\n' </proc/$PPID/environ"

    assert {:ok, %{"exit_code" => 0, "stdout" => environ}} =
             run(context, "shell", %{"command" => command})

    refute environ =~ "WANDA_EXECUTOR_TOKEN"
  end

  test "a request that runs out of time is killed, and the guest stays", context do
    {:ok, guest} = start_guest(context, Path.expand("guest/wanda-executor"), kill_within: 5_000)
    fields = %{"argv" => ["/bin/sh", "-c", "echo $$ > pid; exec sleep 100"]}

    assert {:error, "timeout", _} = Guest.request(guest, "exec", fields, timeout: 2_000)
    pid = written_pid(Path.join(context.tree, "pid"))
    eventually(fn -> not running?(pid) end)
    # The kill was answered, so nothing is left waiting to stop the guest.
    eventually(fn -> :sys.get_state(guest).probe == nil end)
    assert {:ok, _} = Guest.request(guest, "exec", %{"argv" => ["/bin/true"]})
  end

  @tag :capture_log
  test "an executor that a command stopped ends, with what it started", context do
    {:ok, guest} = start_guest(context, Path.expand("guest/wanda-executor"), kill_within: 100)
    monitor = Process.monitor(guest)
    command = "echo $$ > job; echo $PPID > executor; kill -STOP $PPID; exec sleep 100"
    fields = %{"argv" => ["/bin/sh", "-c", command]}

    assert {:error, "timeout", _} = Guest.request(guest, "exec", fields, timeout: 2_000)
    assert_receive {:DOWN, ^monitor, :process, _pid, :unresponsive}, 20_000

    for file <- ["executor", "job"] do
      pid = written_pid(Path.join(context.tree, file))
      eventually(fn -> not running?(pid) end)
    end
  end

  test "a job whose answer came as its caller gave up is ended", context do
    executor =
      fake(context, """
      recv >/dev/null
      : > taken
      while [ ! -e go ]; do sleep 0.01; done
      send '{"id":"r1","type":"final","ok":true,"result":{"job":"job-1"}}'
      while frame=$(recv); do echo "$frame" >> got; done
      """)

    {:ok, guest} = start_guest(context, executor)
    test = self()
    fields = %{"argv" => ["x"]}

    caller =
      spawn(fn ->
        send(test, {:answer, Guest.request(guest, "job_start", fields, timeout: 2_000)})
        Process.sleep(:infinity)
      end)

    on_exit(fn -> Process.exit(caller, :kill) end)
    eventually(fn -> File.exists?(Path.join(context.base, "taken")) end)
    # The answer reaches the guest's mailbox first, and the caller's giving up behind it.
    :sys.suspend(guest)
    File.write!(Path.join(context.base, "go"), "")

    eventually(fn ->
      {:messages, messages} = Process.info(guest, :messages)
      Enum.any?(messages, &match?({:"$gen_call", _, {:abandon, "r1"}}, &1))
    end)

    :sys.resume(guest)
    assert_receive {:answer, {:error, "timeout", _}}, 20_000

    eventually(fn ->
      case File.read(Path.join(context.base, "got")) do
        {:ok, got} -> got =~ ~s("job_kill") and got =~ ~s("job-1")
        {:error, _not_yet} -> false
      end
    end)
  end

  test "output for a job that nobody waits for is dropped", context do
    executor =
      fake(context, """
      recv >/dev/null
      recv >/dev/null
      send '{"id":"r1","type":"stdout","seq":1,"data_b64":"eA=="}'
      send '{"id":"k2","type":"final","ok":true,"result":{}}'
      send '{"id":"r1","type":"final","ok":false,"error":{"code":"killed","message":"x"}}'
      recv >/dev/null
      send '{"id":"r3","type":"final","ok":true,"result":{}}'
      cat >/dev/null
      """)

    {:ok, guest} = start_guest(context, executor)

    assert {:error, "timeout", _} = Guest.request(guest, "job_start", %{}, timeout: 100)
    assert {:ok, %{}} = Guest.request(guest, "stat", %{})
  end

  test "a job that is known to be over is no longer watched for", context do
    start = fn argv ->
      {:ok, %{"job" => job}} = Guest.request(context.guest, "job_start", %{"argv" => argv})
      job
    end

    ended = start.(["/bin/true"])
    killed = start.(["/bin/sleep", "100"])
    assert map_size(:sys.get_state(context.guest).started) == 2

    fields = %{"job" => ended, "timeout_ms" => 20_000}
    assert {:ok, %{"state" => "exited"}} = Guest.request(context.guest, "job_wait", fields)
    assert {:ok, _} = Guest.request(context.guest, "job_kill", %{"job" => killed})
    assert :sys.get_state(context.guest).started == %{}
  end

  @tag :capture_log
  test "an executor that answers nothing stops the guest", context do
    {:ok, guest} = start_guest(context, fake(context, "cat >/dev/null"), kill_within: 100)
    monitor = Process.monitor(guest)

    assert {:error, "timeout", _} = Guest.request(guest, "stat", %{}, timeout: 100)
    assert_receive {:DOWN, ^monitor, :process, _pid, :unresponsive}, 20_000
  end

  @tag :capture_log
  test "an executor that answers one kill and not the next stops the guest", context do
    executor =
      fake(context, """
      recv >/dev/null
      recv >/dev/null
      recv >/dev/null
      recv >/dev/null
      send '{"id":"k3","type":"final","ok":true,"result":{}}'
      cat >/dev/null
      """)

    {:ok, guest} = start_guest(context, executor, kill_within: 1_000)
    monitor = Process.monitor(guest)

    # Both requests are sent before either gives up, so the second kill follows the first.
    1..2
    |> Enum.map(fn _ -> Task.async(fn -> Guest.request(guest, "stat", %{}, timeout: 500) end) end)
    |> Enum.each(&assert({:error, "timeout", _} = Task.await(&1)))

    assert_receive {:DOWN, ^monitor, :process, _pid, :unresponsive}, 20_000
  end

  @tag :capture_log
  test "a guest that takes no more requests is stopped", context do
    monitor = Process.monitor(context.guest)
    # As one that is stuck writing to an executor that no longer reads.
    :sys.suspend(context.guest)

    assert {:error, "unavailable", _} = Guest.request(context.guest, "stat", %{}, hand_over: 100)

    assert_receive {:DOWN, ^monitor, :process, _pid, :unresponsive}, 20_000
  end

  @tag :capture_log
  test "an executor that breaks the protocol stops the guest", context do
    for frame <- [
          ~s({"id":"r1","type":"stdout","seq":2,"data_b64":"eA=="}),
          ~s({"id":"r1","type":"stdout","seq":1,"data_b64":"!"}),
          ~s({"id":"r1","type":"progress"})
        ] do
      body = "recv >/dev/null; send '#{frame}'; cat >/dev/null"
      {:ok, guest} = start_guest(context, fake(context, body))
      monitor = Process.monitor(guest)

      assert {:error, "unavailable", _} = Guest.request(guest, "stat", %{})
      assert_receive {:DOWN, ^monitor, :process, _pid, :protocol}, 20_000
    end
  end

  @tag :capture_log
  test "a guest does not start without an executor that greets it", context do
    missing = Path.join(context.base, "missing")
    assert {:error, {{:executor, :enoent}, _}} = start_guest(context, missing)

    refusing = ~s(recv >/dev/null; send '{"type":"error","reason":"token"}')
    assert {:error, {:refused, _}} = start_guest(context, fake(context, "", refusing))

    exiting = "recv >/dev/null; exit 3"
    assert {:error, {{:executor_exit, 3}, _}} = start_guest(context, fake(context, "", exiting))

    silent = fake(context, "", "cat >/dev/null")

    assert {:error, {:greeting_timeout, _}} = start_guest(context, silent, greet_within: 100)
  end

  test "arguments that are not as a tool takes them are refused", context do
    assert {:error, _} = run(context, "read", %{"path" => 1})
    assert {:error, _} = run(context, "edit", %{"path" => "a", "old" => "x"})
    assert {:error, _} = run(context, "shell", %{"command" => ""})
    assert {:error, _} = run(context, "shell", %{"command" => "true", "timeout_ms" => 0})
    assert {:error, _} = run(context, "shell", %{"command" => "true", "cwd" => 1})
    assert run(context, "browse", %{}) == {:error, "there is no such tool"}
  end
end
