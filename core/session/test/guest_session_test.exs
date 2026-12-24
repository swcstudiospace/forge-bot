# Origin: forge
defmodule Forge.GuestSessionTest.Provider do
  @moduledoc """
  A model that follows a script: after `n` results since the last input it asks for the `n`th call,
  and when the script is done it says so.
  """
  @behaviour Forge.Provider

  @impl true
  def reply(context, _nudge, _emit, opts) do
    done =
      context
      |> Enum.reverse()
      |> Enum.take_while(&(&1["role"] != "user"))
      |> Enum.count(&(&1["role"] == "tool"))

    case Enum.at(opts[:script], done) do
      nil -> {:ok, %{stop: "end", text: "done"}}
      call -> {:ok, %{stop: "tool_use", calls: [call]}}
    end
  end
end

defmodule Forge.GuestSessionTest.Approve do
  @moduledoc false
  @behaviour Forge.Approver

  @impl true
  def approve?(_call, _opts), do: true
end

defmodule Forge.GuestSessionTest do
  @moduledoc """
  One session from a prompt to a result with its tools in a guest, and what is left of it when the
  session or the guest is killed (roadmap, Phase 7).
  """
  use ExUnit.Case, async: true

  alias Forge.{Core, Guest, Host, Journal}
  alias Forge.GuestSessionTest.{Approve, Provider}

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
    executor = Path.expand("guest/forge-executor")
    start_supervised!({Guest, executor: executor, root: tree, name: guest})
    %{base: base, tree: tree, guest: guest, root: Path.join(base, "sessions")}
  end

  defp host(context, script) do
    name = :"host#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Host.start_link(
        name: name,
        root: context.root,
        core: Core.command(Path.expand("core/main/forge_core")),
        tools: Forge.Executor.Guest.tools(),
        provider: {Provider, script: script},
        executor: {Forge.Executor.Guest, guest: context.guest},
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
    do: assert_receive({:forge, @session, {:turn_ended, ^reason}}, 60_000)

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
      call("edit", %{"path" => "greet.sh", "old" => "hello", "new" => "forge"}),
      shell("sh greet.sh; while [ ! -e go ]; do sleep 0.01; done; echo after"),
      call("read", %{"path" => "../secret"})
    ])

    # The output arrives while the command still waits to be let go.
    assert_receive {:forge, @session, {:output, id, {"stdout", "forge\n"}}}, 60_000
    File.write!(Path.join(context.tree, "go"), "")
    ended()

    [read, edit, ran, escape] = assert_one_result_each(context)
    assert ran == id
    assert File.read!(Path.join(context.tree, "greet.sh")) == "echo forge\n"

    outcomes = Map.new(of_kind(context, "outcome"), &{&1["id"], {&1["ok"], &1["content"]}})
    assert {true, %{"content" => "echo hello\n"}} = outcomes[read]
    assert {true, %{"path" => "greet.sh"}} = outcomes[edit]
    assert {true, %{"exit_code" => 0, "stdout" => "forge\nafter\n"}} = outcomes[ran]
    assert {false, "outside_tree: " <> _} = outcomes[escape]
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
