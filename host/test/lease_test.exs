# Origin: forge
defmodule Forge.LeaseTest do
  use ExUnit.Case, async: true

  alias Forge.Lease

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
