# Origin: wanda
defmodule Wanda.GuestSessionTest.Provider do
  @moduledoc """
  A model that follows a script: after `n` results since the last input it asks for the `n`th call,
  and when the script is done it says so. With `count: :all` it counts every result there is.
  """
  @behaviour Wanda.Provider

  @impl true
  def reply(context, _nudge, _emit, opts) do
    done =
      context
      |> Enum.reverse()
      |> Enum.take_while(&(opts[:count] == :all or &1["role"] != "user"))
      |> Enum.count(&(&1["role"] == "tool"))

    case Enum.at(opts[:script], done) do
      nil -> {:ok, %{stop: "end", text: "done"}}
      # A call that depends on what came before it is a function of the context.
      call when is_function(call, 1) -> {:ok, %{stop: "tool_use", calls: [call.(context)]}}
      call -> {:ok, %{stop: "tool_use", calls: [call]}}
    end
  end
end

defmodule Wanda.GuestSessionTest.Approve do
  @moduledoc false
  @behaviour Wanda.Approver

  @impl true
  def approve?(_call, _opts), do: true
end

defmodule Wanda.GuestSessionTest do
  @moduledoc """
  One session from a prompt to a result with its tools in a guest, and what is left of it when the
  session or the guest is killed (roadmap, Phase 7).
  """
  use ExUnit.Case, async: true

  alias Wanda.{Core, Guest, Host, Journal}
  alias Wanda.GuestSessionTest.{Approve, Provider}

  @moduletag timeout: 280_000
  @moduletag :capture_log
  @session "s1"

  setup do
    base =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "guest-session-#{System.unique_integer([:positive])}"
      )

    tree = Path.join(base, "tree")
    File.mkdir_p!(tree)
    File.write!(Path.join(base, "secret"), "outside")
    on_exit(fn -> File.rm_rf!(base) end)

    guest = :"guest#{System.unique_integer([:positive])}"
    executor = Path.expand("guest/wanda-executor")
    start_supervised!({Guest, executor: executor, root: tree, name: guest})
    %{base: base, tree: tree, guest: guest, root: Path.join(base, "sessions")}
  end

  defp core, do: Core.command(Path.expand("core/main/wanda_core"))

  defp host(context, script, provider \\ []) do
    name = :"host#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Host.start_link(
        name: name,
        root: context.root,
        core: core(),
        tools: Wanda.Executor.Guest.tools(),
        provider: {Provider, [script: script] ++ provider},
        executor: {Wanda.Executor.Guest, guest: context.guest, core: core()},
        approver: {Approve, nil},
        backoff: {10, 100},
        recover_every_ms: 1
      )

    Process.unlink(pid)
    on_exit(fn -> stop(pid) end)
    :ok = Host.subscribe(name, @session)
    :ok = input(name, "u1")
    name
  end

  defp stop(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _already -> :ok
  end

  defp input(host, id),
    do: Host.input(host, @session, %{id: id, lane: :steering, source: :operator, content: "go"})

  defp call(name, args), do: %{name: name, args: args}
  defp shell(command), do: call("shell", %{"command" => command})

  defp entries(context) do
    {:ok, commits} = Journal.read(Path.join(context.root, @session))
    Enum.flat_map(commits, & &1.entries)
  end

  defp of_kind(context, kind), do: Enum.filter(entries(context), &(&1["kind"] == kind))

  defp ended(reason \\ "text_response"),
    do: assert_receive({:wanda, @session, {:turn_ended, ^reason}}, 60_000)

  # Exactly one result for each call that the model made, in order.
  defp assert_one_result_each(context) do
    calls =
      for %{"kind" => "assistant", "calls" => calls} <- entries(context),
          %{"id" => id} <- calls,
          do: id

    assert Enum.map(of_kind(context, "result"), & &1["id"]) == calls
    calls
  end

  defp eventually(check, tries \\ 3_000) do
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

  defp running?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> not String.contains?(stat, ") Z ")
      {:error, _gone} -> false
    end
  end

  defp written_pid(context) do
    eventually(fn ->
      case File.read(Path.join(context.tree, "pid")) do
        {:ok, text} -> String.ends_with?(text, "\n") && String.trim(text)
        {:error, _not_yet} -> false
      end
    end)
  end

  test "a prompt is read, edited and run to a result, with one result for each call", context do
    File.write!(Path.join(context.tree, "greet.sh"), "echo hello\n")

    host(context, [
      call("read", %{"path" => "greet.sh"}),
      call("edit", %{"path" => "greet.sh", "old" => "hello", "new" => "wanda"}),
      shell("sh greet.sh; while [ ! -e go ]; do sleep 0.01; done; echo after"),
      call("read", %{"path" => "../secret"})
    ])

    # The output arrives while the command still waits to be let go.
    assert_receive {:wanda, @session, {:output, id, {"stdout", "wanda\n"}}}, 60_000
    File.write!(Path.join(context.tree, "go"), "")
    ended()

    [read, edit, ran, escape] = assert_one_result_each(context)
    assert ran == id
    assert File.read!(Path.join(context.tree, "greet.sh")) == "echo wanda\n"

    outcomes = Map.new(of_kind(context, "outcome"), &{&1["id"], {&1["ok"], &1["content"]}})
    assert {true, %{"content" => "1:echo hello\n", "total_lines" => 1}} = outcomes[read]
    assert {true, %{"path" => "greet.sh"}} = outcomes[edit]
    assert {true, %{"exit_code" => 0, "stdout" => "wanda\nafter\n"}} = outcomes[ran]
    assert {false, "outside_tree: " <> _} = outcomes[escape]
  end

  defp tag(data),
    do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  defp job_of(context) do
    Enum.find_value(context, fn
      %{"name" => "job_start", "content" => %{"job" => job}} -> job
      _other -> nil
    end)
  end

  defp outcomes(context),
    do: Enum.map(of_kind(context, "outcome"), &{&1["ok"], &1["content"]})

  test "a tree is searched and edited by line, and a stale or unseen line is refused", context do
    File.mkdir_p!(Path.join(context.tree, "src"))
    before = Enum.map_join(1..40, fn n -> "line #{n}\n" end)
    File.write!(Path.join(context.tree, "src/a.txt"), before)
    changed = String.replace(before, "line 20\n", "changed 20\n")

    edit = fn tag, from, lines ->
      call("edit", %{
        "path" => "src/a.txt",
        "tag" => tag,
        "edits" => [%{"from" => from, "to" => from, "lines" => lines}]
      })
    end

    host(context, [
      call("search", %{"pattern" => "line 2$|line 20$", "glob" => "*.txt"}),
      # Line 30 was not among those that the search showed.
      edit.(tag(before), 30, ["x"]),
      edit.(tag(before), 20, ["changed 20"]),
      # The old version's numbers no longer hold.
      edit.(tag(before), 2, ["x"]),
      # Its result showed the lines around the change with their numbers, and no others.
      edit.(tag(changed), 21, ["changed 21"]),
      call("write", %{"path" => "src/a.txt", "content" => "gone"}),
      call("write", %{"path" => "new/b.txt", "content" => "one\ntwo\n"}),
      edit_new(tag("one\ntwo\n")),
      call("list", %{"path" => "new"})
    ])

    ended()
    assert_one_result_each(context)

    assert [
             {true, %{"files" => [%{"content" => "2:line 2\n20:line 20\n"}]}},
             {false, "line 30 was not shown to you" <> _},
             {true, %{"total_lines" => 40, "content" => shown}},
             {false, "the file has changed since it was read" <> _},
             {true, _},
             {false, "you were shown only part of this file (not line 1)" <> _},
             {true, _},
             {true, _},
             {true, %{"entries" => [%{"name" => "b.txt", "kind" => "file"}]}}
           ] = outcomes(context)

    assert shown =~ "17:line 17\n" and shown =~ "20:changed 20\n" and shown =~ "23:line 23\n"
    refute shown =~ "24:"

    assert File.read!(Path.join(context.tree, "src/a.txt")) ==
             String.replace(changed, "line 21\n", "changed 21\n")

    assert File.read!(Path.join(context.tree, "new/b.txt")) == "one\nsecond\n"
  end

  defp edit_new(tag),
    do:
      call("edit", %{
        "path" => "new/b.txt",
        "tag" => tag,
        "edits" => [%{"from" => 2, "to" => 2, "lines" => ["second"]}]
      })

  test "a job runs on, is read in pieces and leaves nothing when it is ended", context do
    job = fn name ->
      fn messages -> call(name, %{"job" => job_of(messages)}) end
    end

    host(context, [
      call("job_start", %{"command" => "echo $$ > pid; echo one; sleep 100 & echo two; wait"}),
      # Waits long enough for both lines, not for the job.
      fn messages -> call("job_wait", %{"job" => job_of(messages), "timeout_ms" => 3_000}) end,
      job.("job_poll"),
      job.("job_kill")
    ])

    ended()
    assert_one_result_each(context)

    assert [
             {true, %{"job" => _}},
             {true, %{"state" => "running", "stdout" => "one\ntwo\n"}},
             {true, %{"state" => "running", "stdout" => ""}},
             {true, %{"ended_it" => true, "killed" => true}}
           ] = outcomes(context)

    pid = written_pid(context)
    eventually(fn -> not running?(pid) end)
  end

  test "steering ends a wait for a job, and the job goes on", context do
    script = [
      call("job_start", %{"command" => "echo $$ > pid; echo started; exec sleep 100"}),
      fn messages -> call("job_wait", %{"job" => job_of(messages), "timeout_ms" => 600_000}) end
    ]

    host = host(context, script, count: :all)

    assert_receive {:wanda, @session, {:output, _id, {"stdout", "started\n"}}}, 60_000
    :ok = input(host, "u2")
    ended()

    assert [{true, _}, {true, %{"state" => "running"}}] = Enum.take(outcomes(context), 2)
    assert running?(written_pid(context))
  end

  test "a session killed while a command runs kills it, and does not run it again", context do
    host = host(context, [shell("echo $$ >> runs; echo $$ > pid; exec sleep 100")])
    pid = written_pid(context)

    [{warden, _}] = Registry.lookup(Module.concat(host, Registry), @session)
    {:ok, session} = GenServer.call(warden, :session)
    Process.exit(session, :kill)

    ended()
    eventually(fn -> not running?(pid) end)
    assert_one_result_each(context)
    assert [%{"status" => "unknown"}] = of_kind(context, "result")
    assert File.read!(Path.join(context.tree, "runs")) == pid <> "\n"
  end

  test "a cancel kills the command and ends the turn", context do
    host = host(context, [shell("echo $$ > pid; exec sleep 100")])
    pid = written_pid(context)

    assert Host.cancel(host, @session) == :ok
    ended("interrupted")
    eventually(fn -> not running?(pid) end)
    assert_one_result_each(context)
  end

  test "a guest that dies fails the call, and the next one runs in a new guest", context do
    host(context, [
      shell("echo $$ > pid; exec sleep 100"),
      shell("echo again")
    ])

    pid = written_pid(context)
    old = Process.whereis(context.guest)
    {:os_pid, executor} = Port.info(:sys.get_state(old).port, :os_pid)
    {_output, 0} = System.cmd("kill", ["-KILL", Integer.to_string(executor)])

    ended()
    assert_one_result_each(context)
    # The supervisor had a new guest up by the time the model asked again.
    assert [%{"ok" => false}, %{"ok" => true}] = of_kind(context, "outcome")
    # A killed executor cannot end what it started; in a guest the machine does that.
    System.cmd("kill", ["-KILL", pid])
  end
end
