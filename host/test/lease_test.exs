# Origin: wanda
defmodule Wanda.LeaseTest do
  use ExUnit.Case, async: true

  alias Wanda.Lease

  setup do
    dir =
      Path.join(
        System.get_env("TEST_TMPDIR", System.tmp_dir!()),
        "lease-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "a live holder keeps the lease, and a dead one loses it", %{dir: dir} do
    test = self()

    holder =
      spawn(fn ->
        send(test, {:acquired, Lease.acquire(dir)})
        Process.sleep(:infinity)
      end)

    assert_receive {:acquired, {:ok, first}}, 30_000
    assert Lease.acquire(dir) == {:error, :locked}
    assert Lease.held?(first)

    monitor = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}, 30_000

    assert {:ok, %{epoch: 2}} = Lease.acquire(dir)
    refute Lease.held?(first)
  end

  test "a released lease is free, and its epoch is not used again", %{dir: dir} do
    {:ok, first} = Lease.acquire(dir)
    Lease.release(first)
    refute Lease.held?(first)

    assert {:ok, %{epoch: 2}} = Lease.acquire(dir)
    refute Lease.held?(first)
  end

  test "a process id that now belongs to another process does not hold the lease", %{dir: dir} do
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "lease.7"),
      JSON.encode!(%{
        "os_pid" => "1",
        "started" => "0",
        "boot" => "other",
        "process" => "<0.1.0>"
      })
    )

    assert {:ok, %{epoch: 8}} = Lease.acquire(dir)
  end

  test "a lease file that names no process of this node holds nothing", %{dir: dir} do
    {:ok, first} = Lease.acquire(dir)
    file = Path.join(dir, "lease.#{first.epoch}")
    holder = file |> File.read!() |> JSON.decode!()
    File.write!(file, JSON.encode!(%{holder | "process" => "nonsense"}))

    assert {:ok, %{epoch: 2}} = Lease.acquire(dir)
  end

  test "a lease of another OS process holds as long as that process lives", %{dir: dir} do
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:exit_status, args: ["600"]])
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("/bin/sh", ["-c", "kill -9 #{os_pid} 2>/dev/null"]) end)

    File.mkdir_p!(dir)
    stat = File.read!("/proc/#{os_pid}/stat")

    File.write!(
      Path.join(dir, "lease.1"),
      JSON.encode!(%{
        "os_pid" => Integer.to_string(os_pid),
        "started" => stat |> String.split(")") |> List.last() |> String.split() |> Enum.at(19),
        "boot" => String.trim(File.read!("/proc/sys/kernel/random/boot_id")),
        "process" => "<0.1.0>"
      })
    )

    assert Lease.acquire(dir) == {:error, :locked}

    {_output, 0} = System.cmd("/bin/sh", ["-c", "kill -9 #{os_pid}"])
    assert_receive {^port, {:exit_status, _status}}, 30_000

    assert {:ok, %{epoch: 2}} = Lease.acquire(dir)
  end

  # The claimant is held, by a `stat` that is a pipe, between reading the newest epoch and claiming
  # the next, while a later one is taken.
  test "a claimant that another has overtaken is not given the lease", %{dir: dir} do
    proc = Path.join(dir, "proc")
    boot = Path.join(proc, "sys/kernel/random")
    File.mkdir_p!(boot)
    File.write!(Path.join(boot, "boot_id"), "boot")
    File.mkdir_p!(Path.join(proc, System.pid()))
    stat = "1 (x) " <> String.duplicate("0 ", 30)
    File.write!(Path.join([proc, System.pid(), "stat"]), stat)

    holder = %{"os_pid" => "holder", "started" => "1", "boot" => "boot", "process" => "<0.1.0>"}
    File.write!(Path.join(dir, "lease.1"), JSON.encode!(holder))
    File.mkdir_p!(Path.join(proc, "holder"))
    pipe = Path.join([proc, "holder", "stat"])
    {_output, 0} = System.cmd("mkfifo", [pipe])

    claimant = Task.async(fn -> Lease.acquire(dir, proc) end)

    # The shell can open the pipe only once the claimant reads it.
    script = ~s(exec 3>"$0" && : >"$1" && printf '%s' "$2" >&3)
    args = ["-c", script, pipe, Path.join(dir, "lease.3"), stat]
    {_output, 0} = System.cmd("/bin/sh", args)

    assert Task.await(claimant, 30_000) == {:error, :locked}
    refute File.exists?(Path.join(dir, "lease.2"))
  end

  test "without /proc no lease is given", %{dir: dir} do
    assert Lease.acquire(dir, Path.join(dir, "no-proc")) == {:error, :no_proc}
    refute File.exists?(dir)
  end

  test "directories that are missing are made", %{dir: dir} do
    nested = Path.join([dir, "sessions", "one"])

    assert {:ok, lease} = Lease.acquire(nested)
    assert Lease.held?(lease)
  end

  test "a lease whose directory is gone is not held", %{dir: dir} do
    {:ok, lease} = Lease.acquire(dir)
    File.rm_rf!(dir)

    refute Lease.held?(lease)
  end

  test "a lease stays lost after later holders have removed its file", %{dir: dir} do
    {:ok, first} = Lease.acquire(dir)

    # Each gives its lease up, so that the next may claim. The files of the first are pruned.
    Enum.reduce(1..3, first, fn _later, previous ->
      Lease.release(previous)
      {:ok, next} = Lease.acquire(dir)
      next
    end)

    refute File.exists?(Path.join(dir, "lease.#{first.epoch}"))

    refute Lease.held?(first)
  end

  test "only one of many claimants gets it", %{dir: dir} do
    File.mkdir_p!(dir)
    test = self()

    claimants =
      for _number <- 1..20 do
        spawn(fn ->
          receive do: (:go -> send(test, {:claim, Lease.acquire(dir)}))
          Process.sleep(:infinity)
        end)
      end

    Enum.each(claimants, &send(&1, :go))
    claims = for _number <- 1..20, do: receive(do: ({:claim, claim} -> claim))

    assert Enum.count(claims, &match?({:ok, _lease}, &1)) == 1
    Enum.each(claimants, &Process.exit(&1, :kill))
  end
end
