# Origin: wanda
defmodule Wanda.PolicySessionTest.Provider do
  @moduledoc """
  A model that asks for the calls that it was given after each input, and says `done` once their
  results have come back.
  """
  @behaviour Wanda.Provider

  @impl true
  def reply(context, _nudge, _emit, calls) do
    case Enum.reverse(context) do
      [%{"role" => "user"} | _earlier] -> {:ok, %{stop: "tool_use", calls: calls}}
      _answered -> {:ok, %{stop: "end", text: "done"}}
    end
  end
end

defmodule Wanda.PolicySessionTest.Executor do
  @moduledoc false
  @behaviour Wanda.Executor

  @impl true
  def run(call, _emit, test) do
    send(test, {:ran, call.name})
    {:ok, "ran"}
  end
end

defmodule Wanda.PolicySessionTest.Operator do
  @moduledoc "Answers when the test says so, or at once with what it was set up with."
  @behaviour Wanda.Approver
  @behaviour Wanda.Questioner

  @impl Wanda.Approver
  def approve?(call, {test, answer}), do: answered(test, {:approval, call.name}, answer)

  @impl Wanda.Questioner
  def ask(question, {test, answer}), do: answered(test, {:question, question.question}, answer)

  defp answered(test, what, :wait) do
    send(test, {what, self()})

    receive do
      {:answer, answer} -> answer
    end
  end

  defp answered(test, what, answer) do
    send(test, {what, self()})
    answer
  end
end

defmodule Wanda.PolicySessionTest do
  @moduledoc """
  The policy, plan mode and questions through the host and the real core (roadmap, Phase 9).
  """
  use ExUnit.Case, async: true

  alias Wanda.{Clarify, Core, Host, Journal}
  alias Wanda.PolicySessionTest.{Executor, Operator, Provider}

  @moduletag timeout: 280_000
  @moduletag :capture_log
  @session "s1"

  @tools [
    %{"name" => "read", "class" => "read", "decision" => "allow"},
    %{"name" => "write", "class" => "write", "decision" => "allow"},
    %{"name" => "shell", "class" => "execute", "decision" => "ask"},
    %{"name" => "send", "class" => "external"},
    %{"name" => "post", "class" => "external", "decision" => "allow"}
  ]

  setup do
    root =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "policy-session-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp host(context, asked, opts \\ []) do
    name = :"policy#{System.unique_integer([:positive])}"
    calls = Enum.map(asked, fn {tool, args} -> %{name: tool, args: args} end)

    defaults = [
      name: name,
      root: context.root,
      core: Core.command(Path.expand("core/main/wanda_core")),
      tools: @tools ++ [Clarify.declaration()],
      provider: {Provider, calls},
      executor: {Executor, self()},
      approver: {Operator, {self(), true}},
      backoff: {10, 100},
      recover_every_ms: 1
    ]

    {:ok, pid} = Host.start_link(Keyword.merge(defaults, opts))
    Process.unlink(pid)
    on_exit(fn -> stop(pid) end)
    :ok = Host.subscribe(name, @session)
    name
  end

  defp stop(pid) do
    Supervisor.stop(pid)
  catch
    :exit, _already -> :ok
  end

  defp calls(names), do: Enum.map(names, &{&1, %{}})

  defp input(host, id, lane \\ :steering),
    do: Host.input(host, @session, %{id: id, lane: lane, source: :operator, content: "do #{id}"})

  defp turn_over do
    assert_receive {:wanda, @session, {:turn_ended, reason}}, 60_000
    assert reason == "text_response"
  end

  defp results(context) do
    {:ok, commits} = Journal.read(Path.join(context.root, @session))

    for %{"kind" => "result"} = row <- Enum.flat_map(commits, & &1.entries),
        do: {row["name"], row["status"], row["why"]}
  end

  defp ran(seen \\ []) do
    receive do
      {:ran, name} -> ran([name | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  test "an external action runs only when it is approved", context do
    host = host(context, calls(~w(send post)), approver: {Operator, {self(), false}})
    :ok = input(host, "u1")
    turn_over()

    # One declares nothing and is denied; the other may only ask, and is refused.
    assert results(context) == [
             {"send", "not_executed", "denied"},
             {"post", "not_executed", "denied"}
           ]

    assert_received {{:approval, "post"}, _}
    refute_received {{:approval, "send"}, _}
    assert ran() == []
  end

  test "an approved action runs, once, and is asked about each time", context do
    host = host(context, calls(~w(post)))

    for id <- ["u1", "u2"] do
      :ok = input(host, id)
      turn_over()
      assert_received {{:approval, "post"}, _}
    end

    assert ran() == ["post", "post"]
  end

  test "a policy that cannot be read lets nothing run", context do
    missing = Path.join(context.root, "no-policy.json")

    host =
      host(context, calls(~w(read write shell post)), policy: {Wanda.Policy.JsonFile, missing})

    :ok = input(host, "u1")
    turn_over()

    assert Enum.all?(results(context), &match?({_, "not_executed", "denied"}, &1))
    refute_received {{:approval, _}, _}
    assert ran() == []
  end

  test "the operator's rules hold over what a tool declares, from the next turn", context do
    File.mkdir_p!(context.root)
    path = Path.join(context.root, "policy.json")
    File.write!(path, ~s({"tools": {"write": "deny", "shell": "allow"}}))
    host = host(context, calls(~w(write shell)), policy: {Wanda.Policy.JsonFile, path})

    :ok = input(host, "u1")
    turn_over()
    assert results(context) == [{"write", "not_executed", "denied"}, {"shell", "ok", nil}]
    refute_received {{:approval, _}, _}
    assert ran() == ["shell"]

    File.write!(path, ~s({"tools": {}}))
    :ok = input(host, "u2")
    turn_over()
    assert ran() == ["write", "shell"]
  end

  test "plan mode writes and executes nothing, after a restart too", context do
    host = host(context, calls(~w(read write shell post)))
    assert Host.mode(host, @session, :plan) == :ok
    :ok = input(host, "u1")
    turn_over()

    assert ran() == ["read"]
    refute_received {{:approval, _}, _}
    {:ok, state} = Host.status(host, @session)
    assert state.mode == "plan"

    # The session is killed, and the process that takes it up reads the mode from the journal.
    [{warden, _}] = Registry.lookup(Module.concat(host, Registry), @session)
    {:ok, session} = GenServer.call(warden, :session)
    Process.exit(session, :kill)
    :ok = retried(fn -> input(host, "u2") end)
    turn_over()
    assert ran() == ["read"]

    assert Host.mode(host, @session, :work) == :ok
    :ok = input(host, "u3")
    turn_over()
    assert ran() == ["read", "write", "shell", "post"]
    assert Host.mode(host, @session, :other) == {:error, :invalid_mode}
  end

  defp retried(attempt, tries \\ 200) do
    case attempt.() do
      :ok ->
        :ok

      {:error, _} when tries > 0 ->
        Process.sleep(20)
        retried(attempt, tries - 1)
    end
  end

  test "an approval that is open when plan mode starts is refused", context do
    host = host(context, calls(~w(shell write)), approver: {Operator, {self(), :wait}})
    :ok = input(host, "u1")
    assert_receive {{:approval, "shell"}, asking}, 60_000
    monitor = Process.monitor(asking)

    assert Host.mode(host, @session, :plan) == :ok
    turn_over()

    assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000

    assert results(context) == [
             {"shell", "not_executed", "denied"},
             {"write", "not_executed", "denied"}
           ]

    assert ran() == []
  end

  test "a question is answered by the operator, in plan mode too", context do
    host =
      host(context, [{"clarify", %{"question" => "Which one?"}}],
        questioner: {Operator, {self(), {:ok, "the first"}}}
      )

    assert Host.mode(host, @session, :plan) == :ok
    :ok = input(host, "u1")
    turn_over()

    assert_received {{:question, "Which one?"}, _}
    assert results(context) == [{"clarify", "ok", nil}]
    {:ok, state} = Host.status(host, @session)

    assert %{"content" => %{"answer" => "the first"}} =
             Enum.find(Wanda.Projection.context(state), &(&1["role"] == "tool"))

    # The question was the host's to put: the executor never saw it.
    assert ran() == []
  end

  test "a new message sets an unanswered question aside", context do
    host =
      host(context, [{"clarify", %{"question" => "Which one?"}}],
        questioner: {Operator, {self(), :wait}}
      )

    :ok = input(host, "u1")
    assert_receive {{:question, _}, first}, 60_000
    monitor = Process.monitor(first)

    :ok = input(host, "u2")
    assert_receive {:DOWN, ^monitor, :process, _, _}, 60_000
    # The new message is answered with the same call, so it is asked again.
    assert_receive {{:question, _}, second}, 60_000
    send(second, {:answer, {:ok, "this one"}})
    turn_over()

    assert results(context) == [{"clarify", "failed", nil}, {"clarify", "ok", nil}]
  end

  test "without a questioner a question is answered by no one", context do
    host = host(context, [{"clarify", %{"question" => "Which one?"}}])
    :ok = input(host, "u1")
    turn_over()
    assert results(context) == [{"clarify", "failed", nil}]
  end
end
