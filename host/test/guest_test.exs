# Origin: forge
defmodule Forge.GuestTest do
  @moduledoc "The guest's tools, against the real executor."
  use ExUnit.Case, async: true

  alias Forge.Executor.Guest, as: Tools
  alias Forge.Guest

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

    executor = Path.expand("guest/forge-executor")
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

  test "a file is made, read and edited, only where the text is there once", context do
    assert run(context, "edit", %{"path" => "a/b.txt", "old" => "", "new" => "one two one"}) ==
             {:ok, %{"path" => "a/b.txt", "size" => 11}}

    assert {:error, "conflict: " <> _} =
             run(context, "edit", %{"path" => "a/b.txt", "old" => "", "new" => "over"})

    assert {:ok, %{"content" => "one two one", "size" => 11, "truncated" => false}} =
             run(context, "read", %{"path" => "a/b.txt"})

    assert run(context, "edit", %{"path" => "a/b.txt", "old" => "one", "new" => "1"}) ==
             {:error, "old is in the file more than once"}

    assert run(context, "edit", %{"path" => "a/b.txt", "old" => "three", "new" => "3"}) ==
             {:error, "old is not in the file"}

    assert {:ok, _} = run(context, "edit", %{"path" => "a/b.txt", "old" => "two", "new" => "2"})
    assert File.read!(Path.join(context.tree, "a/b.txt")) == "one 2 one"

    File.write!(Path.join(context.tree, "overlap"), "aaa")

    assert run(context, "edit", %{"path" => "overlap", "old" => "aa", "new" => "b"}) ==
             {:error, "old is in the file more than once"}
  end

  test "a read is cut at a whole character, and a file that is not text is refused", context do
    File.write!(Path.join(context.tree, "long"), ["a", String.duplicate("é", 200_000)])

    assert {:ok, %{"content" => content, "truncated" => true}} =
             run(context, "read", %{"path" => "long"})

    assert String.valid?(content)
    assert byte_size(content) == 262_143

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

    assert Enum.all?(answers, &match?({:ok, %{"size" => 200_000}}, &1))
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
