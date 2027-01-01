# Origin: wanda
defmodule Wanda.BridgeTest do
  @moduledoc """
  The tools as a model outside drives them: through the bridge, the host, the real core and the
  guest executor.
  """
  use ExUnit.Case, async: true

  alias Wanda.{Bridge, Core, FakeNomad, Guests, Host, Journal}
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
  defp read_file(context, path), do: File.read!(Path.join(context.tree, path))

  # A command that notes each of its runs in `runs`, says that it started, and ends once the test
  # makes `go`.
  @held "echo run >> runs; touch started; while [ ! -e go ]; do sleep 0.05; done; echo done"

  defp with_id(bridge, id, command),
    do: Bridge.call(bridge, make_ref(), "shell", %{"command" => command}, call_id: id)

  # Sends a call without waiting, from this process, so that what it asks next is taken after it.
  defp send_with_id(requests, bridge, ref, id, command) do
    args = %{"command" => command}
    Bridge.send_call(bridge, ref, "shell", args, ref, requests, call_id: id)
  end

  defp received(requests, count) do
    Enum.map_reduce(1..count, requests, fn _each, requests ->
      assert {{:reply, answer}, label, requests} =
               :gen_server.receive_response(requests, 60_000, true)

      {{label, answer}, requests}
    end)
    |> elem(0)
    |> Map.new()
  end

  defp create(bridge, attrs \\ %{}) do
    attrs = Map.merge(%{"title" => "title", "instructions" => "do it", "source" => ""}, attrs)
    Bridge.task_create(bridge, attrs)
  end

  defp created(bridge, attrs \\ %{}) do
    assert {:ok, task} = create(bridge, attrs)
    task["id"]
  end

  defp in_task(bridge, task, command),
    do: Bridge.call(bridge, make_ref(), "shell", %{"command" => command}, task: task)

  # A bridge whose policy asks before every command.
  defp asking(context, opts \\ []) do
    policy = Path.join(context.base, "policy.json")
    File.write!(policy, ~s({"tools": {"shell": "ask"}}))
    bridge(context, :work, [policy: policy] ++ opts)
  end

  defp pending(bridge) do
    eventually(fn -> Bridge.approvals(bridge) != [] end)
    assert [approval] = Bridge.approvals(bridge)
    approval
  end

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
    File.write!(policy, ~s({"tools": {"shell": "deny", "write": "deny"}}))
    bridge = bridge(context, :work, policy: policy)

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

  test "a call id that is repeated while its call runs or waits does not run it again",
       context do
    bridge = bridge(context, :work)
    requests = :gen_server.reqids_new()
    requests = send_with_id(requests, bridge, :first, "a-1", @held)
    eventually(fn -> exists?(context, "started") end)
    requests = send_with_id(requests, bridge, :again, "a-1", @held)
    queued = "echo queued >> queued"
    requests = send_with_id(requests, bridge, :queued, "a-2", queued)
    requests = send_with_id(requests, bridge, :queued_again, "a-2", queued)
    assert %{"running" => "shell"} = Bridge.status(bridge)
    put(context, "go", "")

    answers = received(requests, 4)

    for label <- [:first, :again] do
      assert %{"ok" => true, "content" => %{"stdout" => "done\n"}} = answers[label]
    end

    assert %{"ok" => true} = answers.queued
    assert %{"ok" => true} = answers.queued_again
    assert read_file(context, "runs") == "run\n"
    assert read_file(context, "queued") == "queued\n"
  end

  test "a call id that has finished gives its recorded result, also after a restart", context do
    first = bridge(context, :work)
    command = "echo run >> runs; echo out; exit 3"
    result = with_id(first, "b-1", command)
    assert %{"ok" => false, "status" => "failed", "content" => %{"exit_code" => 3}} = result
    recorded = Map.take(result, ~w(ok status content))

    assert Map.take(with_id(first, "b-1", command), ~w(ok status content)) == recorded
    stop_supervised!(first)

    second = bridge(context, :work)
    assert Map.take(with_id(second, "b-1", command), ~w(ok status content)) == recorded
    assert read_file(context, "runs") == "run\n"
  end

  test "a call cut by a restart is not run again under its call id", context do
    first = bridge(context, :work)
    command = "echo run >> runs; touch started; sleep 60"
    spawn(fn -> with_id(first, "c-1", command) end)
    eventually(fn -> exists?(context, "started") end)
    stop_supervised!(first)

    second = bridge(context, :work)
    assert %{"ok" => false, "status" => status} = with_id(second, "c-1", command)
    # What recovery recorded for the call that was cut, or that there is no record.
    assert status in ["may_have_had_effects", "unknown"]
    assert read_file(context, "runs") == "run\n"
  end

  test "a call that waited for an approval at a restart is not asked about again", context do
    first = asking(context)
    spawn(fn -> with_id(first, "w-1", "touch late") end)
    %{"approval" => approval} = pending(first)
    stop_supervised!(first)

    # The session asks again when it is taken up, but nobody waits for the call any more, so the
    # turn is ended before the bridge takes another.
    second = asking(context)
    assert %{"ok" => true} = call(second, "list", %{})
    assert Bridge.approvals(second) == []
    assert {:error, "not_found", _why} = Bridge.approve(second, approval, true)
    assert %{"ok" => false} = with_id(second, "w-1", "touch late")
    refute exists?(context, "late")
  end

  test "a call id is for one call, and has a form", context do
    bridge = bridge(context, :work)
    assert %{"ok" => true} = with_id(bridge, "d-1", "true")

    for {name, args} <- [{"shell", %{"command" => "touch x"}}, {"list", %{}}] do
      assert %{
               "ok" => false,
               "status" => "not_executed",
               "content" => "this call_id was used for another call"
             } = Bridge.call(bridge, make_ref(), name, args, call_id: "d-1")
    end

    for id <- ["", "a b", "a.b", String.duplicate("a", 61)] do
      assert %{
               "ok" => false,
               "status" => "not_executed",
               "content" => "call_id must be 1 to 60 letters, digits, _ or -"
             } = with_id(bridge, id, "touch x")
    end

    refute exists?(context, "x")
    assert %{"ok" => true} = with_id(bridge, String.duplicate("a", 60), "true")
  end

  test "a call that was cancelled before it ran may be sent again", context do
    bridge = bridge(context, :work)
    requests = send_with_id(:gen_server.reqids_new(), bridge, :running, "e-1", @held)
    eventually(fn -> exists?(context, "started") end)
    requests = send_with_id(requests, bridge, :waiting, "e-2", "touch ran")
    assert :ok = Bridge.cancel(bridge, :waiting)
    put(context, "go", "")

    assert %{"status" => "not_executed", "content" => "cancelled before it ran"} =
             received(requests, 2).waiting

    assert %{"ok" => true} = with_id(bridge, "e-2", "touch ran")
    assert exists?(context, "ran")
  end

  test "a caller that goes does not cancel a call that has a call id", context do
    bridge = bridge(context, :work)
    command = @held <> "; touch finished"
    first = spawn(fn -> with_id(bridge, "f-1", command) end)
    eventually(fn -> exists?(context, "started") end)
    second = spawn(fn -> with_id(bridge, "f-2", "touch later") end)
    eventually(fn -> Bridge.status(bridge)["waiting"] == 1 end)

    for caller <- [second, first] do
      watch = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^watch, :process, _pid, _reason}, 5_000
    end

    assert %{"running" => "shell", "waiting" => 1} = Bridge.status(bridge)
    put(context, "go", "")
    eventually(fn -> exists?(context, "finished") and exists?(context, "later") end)

    assert %{"ok" => true, "content" => %{"stdout" => "done\n"}} =
             with_id(bridge, "f-1", command)

    assert read_file(context, "runs") == "run\n"
  end

  test "a cancel stops a call that has a call id", context do
    bridge = bridge(context, :work)
    requests = send_with_id(:gen_server.reqids_new(), bridge, :running, "g-1", @held)
    eventually(fn -> exists?(context, "started") end)
    assert :ok = Bridge.cancel(bridge, :running)

    assert %{"ok" => false, "status" => status} = received(requests, 1).running
    assert status in ["may_have_had_effects", "unknown"]
  end

  test "a task is created, taken, worked on and reported", context do
    first = bridge(context, :work)

    assert {:ok, task} = create(first, %{"title" => "fix it", "source" => "kanban"})

    assert %{
             "id" => id,
             "title" => "fix it",
             "instructions" => "do it",
             "source" => "kanban",
             "status" => "queued",
             "report" => nil,
             "taken_at" => nil,
             "finished_at" => nil
           } = task

    assert id =~ ~r/\A[0-9a-f]{16}\z/
    assert {:ok, _time, 0} = DateTime.from_iso8601(task["created_at"])
    assert [%{"id" => ^id, "status" => "queued", "source" => "kanban"}] = Bridge.task_list(first)
    assert {:ok, ^task} = Bridge.task_get(first, id)

    assert {:error, "refused", "take the task first"} =
             Bridge.task_report(first, id, "done", "early")

    assert {:ok, %{"status" => "taken", "taken_at" => taken_at}} = Bridge.task_take(first, id)
    assert {:ok, %{"taken_at" => ^taken_at}} = Bridge.task_take(first, id)

    assert %{"ok" => true} = in_task(first, id, "echo in-task")
    directory = Path.join(context.state, "task-#{id}")
    assert File.exists?(Journal.path(directory))
    host = Module.concat(first, "Host")
    assert {:ok, projection} = Host.status(host, "task-#{id}")
    assert Enum.any?(projection.messages, &(&1["role"] == "tool"))

    assert {:ok, done} = Bridge.task_report(first, id, "done", "all fixed")

    assert %{"status" => "done", "report" => "all fixed", "finished_at" => finished_at} = done
    assert is_binary(finished_at)
    assert {:ok, ^done} = Bridge.task_report(first, id, "done", "all fixed")

    for {status, report} <- [{"done", "other"}, {"failed", "all fixed"}] do
      assert {:error, "refused", _why} = Bridge.task_report(first, id, status, report)
    end

    assert {:error, "refused", "the task is finished"} = Bridge.task_take(first, id)

    stop_supervised!(first)
    second = bridge(context, :work)
    assert {:ok, ^done} = Bridge.task_get(second, id)
  end

  test "a call runs in a task only while the task is taken", context do
    bridge = bridge(context, :work)
    id = created(bridge)

    refused = fn task, why ->
      assert %{"ok" => false, "status" => "not_executed", "content" => ^why} =
               in_task(bridge, task, "touch x")
    end

    refused.("0000000000000000", "there is no such task")
    refused.(id, "take the task first")
    assert {:ok, _task} = Bridge.task_take(bridge, id)
    assert {:ok, _task} = Bridge.task_report(bridge, id, "failed", "")
    refused.(id, "the task is finished")
    refute exists?(context, "x")
  end

  test "status says which task the running call is for", context do
    bridge = bridge(context, :work)
    id = created(bridge)
    assert {:ok, _task} = Bridge.task_take(bridge, id)
    running = Task.async(fn -> in_task(bridge, id, @held) end)
    eventually(fn -> exists?(context, "started") end)
    assert %{"task" => ^id} = Bridge.status(bridge)
    put(context, "go", "")
    assert %{"ok" => true} = Task.await(running, 60_000)
    assert %{"task" => nil} = Bridge.status(bridge)
  end

  test "a task's journal does not rotate", context do
    bridge = bridge(context, :work, rotate_at_bytes: 1)
    id = created(bridge)
    assert {:ok, _task} = Bridge.task_take(bridge, id)
    assert %{"ok" => true} = in_task(bridge, id, "true")

    assert %{
             "ok" => false,
             "status" => "not_executed",
             "content" => "the task's journal is full"
           } = in_task(bridge, id, "touch x")

    refute exists?(context, "x")
  end

  test "what a task may hold is bounded", context do
    bridge = bridge(context, :read)

    for attrs <- [
          %{"title" => ""},
          %{"title" => String.duplicate("t", 201)},
          %{"title" => <<255>>},
          %{"instructions" => ""},
          %{"instructions" => String.duplicate("i", 65_537)},
          %{"source" => String.duplicate("s", 101)}
        ] do
      assert {:error, "invalid", _why} = create(bridge, attrs)
    end

    assert Bridge.task_list(bridge) == []

    id =
      created(bridge, %{
        "title" => String.duplicate("t", 200),
        "instructions" => String.duplicate("i", 65_536),
        "source" => String.duplicate("s", 100)
      })

    assert {:ok, _task} = Bridge.task_take(bridge, id)

    for {status, report} <- [
          {"queued", ""},
          {"done", String.duplicate("r", 65_537)},
          {"done", <<255>>}
        ] do
      assert {:error, "invalid", _why} = Bridge.task_report(bridge, id, status, report)
    end

    assert {:error, "not_found", _why} = Bridge.task_get(bridge, "0000000000000000")
  end

  test "only so many tasks are open, and only the newest finished ones are kept", context do
    bridge = bridge(context, :read)
    ids = for _ <- 1..100, do: created(bridge)
    assert {:error, "refused", _why} = create(bridge)

    finish = fn id ->
      assert {:ok, _task} = Bridge.task_take(bridge, id)
      assert {:ok, _task} = Bridge.task_report(bridge, id, "done", "")
    end

    Enum.each(ids, finish)
    one_more = created(bridge)
    finish.(one_more)

    kept = MapSet.new(Bridge.task_list(bridge), & &1["id"])
    assert MapSet.size(kept) == 100
    assert [gone] = Enum.reject([one_more | ids], &(&1 in kept))
    assert {:error, "not_found", _why} = Bridge.task_get(bridge, gone)
  end

  test "a call that the policy asks about runs once it is approved", context do
    bridge = asking(context)
    running = Task.async(fn -> shell(bridge, "touch approved") end)
    approval = pending(bridge)

    assert %{"name" => "shell", "task" => nil, "args" => args} = approval
    assert %{"command" => "touch approved"} = JSON.decode!(args)
    assert {:ok, _time, 0} = DateTime.from_iso8601(approval["asked_at"])
    refute exists?(context, "approved")

    assert :ok = Bridge.approve(bridge, approval["approval"], true)
    assert %{"ok" => true} = Task.await(running, 60_000)
    assert exists?(context, "approved")
    assert Bridge.approvals(bridge) == []

    assert {:error, "not_found", "no such approval: it may have timed out"} =
             Bridge.approve(bridge, approval["approval"], true)
  end

  test "the owner is shown every argument whole, the shortest first", context do
    bridge = asking(context)
    args = %{"command" => "touch long #" <> String.duplicate(" x", 40_000), "cwd" => "."}
    running = Task.async(fn -> call(bridge, "shell", args) end)

    %{"args" => shown, "approval" => approval} = pending(bridge)
    # With the time limit that the bridge gives a command that names none.
    assert JSON.decode!(shown) == Map.put(args, "timeout_ms", 120_000)
    assert shown =~ ~r/\A\{\n  "cwd": /

    assert :ok = Bridge.approve(bridge, approval, false)
    assert %{"ok" => false} = Task.await(running, 60_000)
  end

  test "a command approved late has only what is left of the call's time", context do
    # A tenth of the wait is left after the command's time, which a busy machine needs.
    bridge = asking(context, call_timeout_ms: 20_000)
    eventually(fn -> match?(%{"ok" => true}, call(bridge, "list", %{})) end, 200)
    running = Task.async(fn -> shell(bridge, "sleep 60") end)
    %{"approval" => approval} = pending(bridge)
    # By now the time that the command asked for would run past the call's deadline.
    Process.sleep(6_000)
    assert :ok = Bridge.approve(bridge, approval, true)

    # Its own time ends it, with its output, before the call's deadline would cut it off.
    assert %{"ok" => false, "content" => %{"timed_out" => true}} = Task.await(running, 60_000)
  end

  test "an approval that expired is denied, and can no longer be given" do
    name = :"approvals#{System.unique_integer([:positive])}"
    start_supervised!({Wanda.Bridge.Approvals, name: name})

    asker =
      Task.async(fn -> Wanda.Bridge.Approvals.approve?(%{name: "shell", args: %{}}, name) end)

    eventually(fn -> Wanda.Bridge.Approvals.list(name) != [] end)
    [%{"approval" => approval}] = Wanda.Bridge.Approvals.list(name)

    assert Wanda.Bridge.Approvals.expire(name)
    refute Task.await(asker)
    assert {:error, "not_found", _why} = Wanda.Bridge.Approvals.answer(name, approval, true)
    refute Wanda.Bridge.Approvals.expire(name)
  end

  test "a call that is denied does not run", context do
    bridge = asking(context)
    id = created(bridge)
    assert {:ok, _task} = Bridge.task_take(bridge, id)
    running = Task.async(fn -> in_task(bridge, id, "touch denied") end)

    assert %{"task" => ^id, "approval" => approval} = pending(bridge)
    assert :ok = Bridge.approve(bridge, approval, false)

    assert %{"ok" => false, "status" => "not_executed"} = Task.await(running, 60_000)
    refute exists?(context, "denied")
  end

  test "a cancel drops the approval that the call waits for", context do
    bridge = asking(context)
    requests = send_with_id(:gen_server.reqids_new(), bridge, :asked, "h-1", "touch x")
    %{"approval" => approval} = pending(bridge)
    assert :ok = Bridge.cancel(bridge, :asked)

    assert %{"ok" => false} = received(requests, 1).asked
    eventually(fn -> Bridge.approvals(bridge) == [] end)
    assert {:error, "not_found", _why} = Bridge.approve(bridge, approval, true)
    refute exists?(context, "x")
  end

  test "a call that nobody approves is refused", context do
    # The call's deadline passes while the approval is still open: the host's own limit on an
    # approval is a second at the least.
    bridge = asking(context, call_timeout_ms: 1_000)
    # The session and its executor are up, so that the call gets to its approval well in time.
    eventually(fn -> match?(%{"ok" => true}, call(bridge, "list", %{})) end, 200)

    assert %{
             "ok" => false,
             "status" => "not_executed",
             "content" => "nobody approved it in time"
           } = shell(bridge, "touch x")

    assert Bridge.approvals(bridge) == []
    refute exists?(context, "x")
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
    assert length(Path.wildcard(Path.join(context.state, "bridge-*"))) <= 4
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
