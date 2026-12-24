# Origin: wanda
defmodule Wanda.ToolLayerTest do
  @moduledoc "The guest's tools against a guest that answers as each test says."
  use ExUnit.Case, async: true

  alias Wanda.Executor.Guest, as: Tools

  defmodule FakeGuest do
    @moduledoc false
    use GenServer

    # `answer` gives, for a request, the pieces of its output and its result.
    def start_link(answer), do: GenServer.start_link(__MODULE__, answer)

    @impl true
    def init(answer), do: {:ok, answer}

    @impl true
    def handle_call({:request, op, fields, _ref}, {caller, _tag}, answer) do
      id = "r#{System.unique_integer([:positive])}"
      {pieces, result} = answer.(op, fields)

      for {name, data} <- pieces,
          do: send(caller, {:wanda_guest, self(), id, {:output, name, data}})

      send(caller, {:wanda_guest, self(), id, {:final, result}})
      {:reply, {:ok, id}, answer}
    end
  end

  @hash String.duplicate("a", 64)
  @unread "internal: an answer that cannot be read"

  defp guest(answer), do: start_supervised!({FakeGuest, answer}, id: make_ref())

  defp run(guest, name, args, extra \\ %{}) do
    test = self()

    emit = fn output ->
      send(test, {:output, output})
      :ok
    end

    Tools.run(Map.merge(%{id: "c1", name: name, args: args}, extra), emit, guest: guest)
  end

  defp emitted do
    receive do
      {:output, output} -> [output | emitted()]
    after
      0 -> []
    end
  end

  test "nothing under .git is written or edited, however the path is spelled" do
    test = self()

    guest =
      guest(fn
        "stat", _fields ->
          {[], {:error, "not_found", "no such file or directory"}}

        "write", %{"path" => path} ->
          send(test, {:wrote, path})
          {[], {:ok, %{"hash" => @hash}}}
      end)

    for path <- [
          ".git/config",
          "./.git//hooks/pre-commit",
          "a/../.git/config",
          "sub/.GIT/config",
          "x//.Git/./HEAD",
          "/.git",
          ".git%2fconfig",
          "%2525252egit/config",
          "a/.git:stream",
          ".git%3astream",
          "a/.git%3a%73tream/config"
        ] do
      assert {:error, "nothing under .git" <> _} =
               run(guest, "write", %{"path" => path, "content" => "x"})

      assert {:error, "nothing under .git" <> _} =
               run(guest, "edit", %{"path" => path, "old" => "", "new" => "x"})
    end

    refute_received {:wrote, _path}

    for path <- [".gitignore", ".github/ci.yml", "a.git/b", ".git/../kept"] do
      assert {:ok, _} = run(guest, "write", %{"path" => path, "content" => "x"})
      assert_received {:wrote, ^path}
    end
  end

  test "a command's live output is passed on in whole characters" do
    pieces = [
      {"stdout", <<"caf", 0xC3>>},
      {"stderr", <<0xE2, 0x82>>},
      {"stdout", <<0xA9, "!", 0xC3>>},
      {"stderr", <<0xAC>>}
    ]

    result = %{
      "exit_code" => 0,
      "timed_out" => false,
      "killed" => false,
      "stdout_truncated" => false,
      "stderr_truncated" => false
    }

    guest = guest(fn "exec", _fields -> {pieces, {:ok, result}} end)

    assert {:ok, %{"stdout" => "café!�", "stderr" => "€"}} =
             run(guest, "shell", %{"command" => "x"})

    # The half that nothing completes is passed on at the end, invalid bytes
    # replaced exactly as in the result, not raw.
    assert emitted() == [
             {"stdout", "caf"},
             {"stdout", "é!"},
             {"stderr", "€"},
             {"stdout", "�"}
           ]
  end

  test "an answer that lacks what is read from it is an error, not a crash" do
    empty = guest(fn _op, _fields -> {[], {:ok, %{}}} end)

    assert run(empty, "read", %{"path" => "a"}) == {:error, @unread}
    assert run(empty, "list", %{}) == {:error, @unread}
    assert run(empty, "search", %{"pattern" => "a"}) == {:error, @unread}
    assert run(empty, "job_start", %{"command" => "x"}) == {:error, @unread}
    assert run(empty, "job_poll", %{"job" => "j"}) == {:error, @unread}
    assert run(empty, "job_wait", %{"job" => "j"}) == {:error, @unread}
    assert run(empty, "job_kill", %{"job" => "j"}) == {:error, @unread}
    assert {:error, %{"error" => @unread}} = run(empty, "shell", %{"command" => "x"})

    new =
      guest(fn
        "stat", _fields -> {[], {:error, "not_found", "no such file or directory"}}
        "write", _fields -> {[], {:ok, %{}}}
      end)

    assert run(new, "write", %{"path" => "a", "content" => "x"}) == {:error, @unread}

    partial =
      guest(fn
        "search", _fields ->
          files = [%{"path" => "a", "matches" => []}]
          {[], {:ok, %{"files" => files, "truncated" => false, "skipped" => 0}}}

        "read", _fields ->
          {[], {:ok, %{"data_b64" => "", "hash" => @hash, "eof" => true}}}

        "job_kill", _fields ->
          {[], {:ok, nil}}
      end)

    assert run(partial, "search", %{"pattern" => "a"}) == {:error, @unread}
    assert run(partial, "read", %{"path" => "a"}) == {:error, @unread}
    assert run(partial, "job_kill", %{"job" => "j"}) == {:error, @unread}
  end

  test "a job_kill that ended nothing may still say exit_code is nil" do
    guest =
      guest(fn "job_kill", _fields ->
        {[], {:ok, %{"ended_it" => false, "exit_code" => nil, "signal" => nil}}}
      end)

    assert {:ok, %{"ended_it" => false, "exit_code" => nil, "job" => "j"}} =
             run(guest, "job_kill", %{"job" => "j"})
  end

  test "an edit or shell option that is no decision is refused when the tools are declared" do
    for opts <- [[edit: "alow"], [shell: :ask], [edit: nil], [shell: ""]] do
      assert_raise ArgumentError, fn -> Tools.tools(opts) end
    end

    for decision <- ["allow", "ask", "deny"] do
      assert [_ | _] = Tools.tools(edit: decision, shell: decision)
    end
  end

  test "plan mode, which runs only reads, does not let a job be ended" do
    reads = for %{"class" => "read", "name" => name} <- Tools.tools(), do: name
    assert Enum.sort(reads) == ~w(job_poll job_wait list read search)
    assert %{"class" => "execute"} = Enum.find(Tools.tools(), &(&1["name"] == "job_kill"))
  end

  test "two looks at one job in one reply do not give the same output twice" do
    state = %{
      "state" => "running",
      "more" => false,
      "stdout_next" => 4,
      "stderr_next" => 0,
      "stdout_lost" => 0,
      "stderr_lost" => 0
    }

    guest = guest(fn "job_wait", _fields -> {[{"stdout", "one\n"}], {:ok, state}} end)

    calls =
      for {id, name} <- [{"c1", "job_poll"}, {"c2", "job_wait"}],
          do: %{"id" => id, "name" => name, "args" => %{"job" => "j"}}

    reply = %{"role" => "assistant", "text" => "", "calls" => calls}

    look = fn %{"id" => id, "name" => name, "args" => args}, messages ->
      call = %{id: id, name: name, args: args}
      run(guest, name, args, Map.put(call, :context, Tools.context(call, messages, [])))
    end

    [first, second] = calls
    assert {:ok, %{"stdout" => "one\n", "stdout_next" => 4} = given} = look.(first, [reply])
    assert emitted() == [{"stdout", "one\n"}]

    assert {:ok, %{"stdout" => "", "state" => "running"} = again} = look.(second, [reply])
    refute is_map_key(again, "stdout_next")
    assert emitted() == []

    # Once the first has answered in the context, the second goes on from where it ended.
    answered = %{"role" => "tool", "id" => "c1", "name" => "job_poll", "content" => given}
    assert {:ok, %{"stdout_next" => _}} = look.(second, [reply, answered])

    # With a third look in the same reply, the second answered as a repeat (no
    # offsets): the third is a repeat too, not a re-read from the first's offsets.
    third = %{"id" => "c3", "name" => "job_poll", "args" => %{"job" => "j"}}
    reply3 = %{"role" => "assistant", "text" => "", "calls" => calls ++ [third]}
    repeat_result = %{"role" => "tool", "id" => "c2", "name" => "job_wait", "content" => again}
    assert {:ok, %{"stdout" => ""} = third_again} = look.(third, [reply3, answered, repeat_result])
    refute is_map_key(third_again, "stdout_next")
  end

  test "an older guest without offsets: a cut character is read again at the next look" do
    guest =
      guest(fn "job_wait", fields ->
        if fields["stdout_from"] == 0 do
          {[{"stdout", <<"caf", 0xC3>>}], {:ok, %{"state" => "running", "more" => false}}}
        else
          {[{"stdout", <<0xC3, 0xA9, "!">>}], {:ok, %{"state" => "exited", "more" => false}}}
        end
      end)

    look = fn from ->
      run(guest, "job_poll", %{"job" => "j"}, %{context: %{stdout: from, stderr: 0}})
    end

    # `live/1` stores the raw piece (cut bytes included), so the fallback offset is the
    # raw count backed off by the cut byte: 4 - 1 = 3, and the next look re-reads it.
    assert {:ok, %{"stdout" => "caf", "stdout_next" => 3}} = look.(0)
    assert emitted() == [{"stdout", "caf"}]
    assert {:ok, %{"stdout" => "é!", "stdout_next" => 6}} = look.(3)
    assert emitted() == [{"stdout", "é!"}]
  end
end
