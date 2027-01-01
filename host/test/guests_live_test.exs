# Origin: wanda
defmodule Wanda.GuestsLiveTest do
  @moduledoc """
  Guests on a Nomad that runs, as `deploy/guests/install.sh` leaves a server. Run it there by name:

      bazel test //host:guests_live_test --test_output=streamed

  It reads Nomad's address, token and certificates from `WANDA_GUESTS_ENV` (`/etc/wanda/guests.env`), runs the
  `nomad` at `WANDA_NOMAD_CLI`, and tries each kernel of `WANDA_GUEST_KERNELS` (`asterinas linux`).
  """
  use ExUnit.Case, async: false

  alias Wanda.Executor.Guest, as: Tools
  alias Wanda.Guests

  @moduletag timeout: 600_000

  setup_all do
    settings =
      System.get_env("WANDA_GUESTS_ENV", "/etc/wanda/guests.env")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Map.new(&List.to_tuple(String.split(&1, "=", parts: 2)))

    %{
      nomad: [
        address: Map.fetch!(settings, "WANDA_NOMAD_ADDR"),
        token: Map.fetch!(settings, "WANDA_NOMAD_TOKEN"),
        cacert: Map.fetch!(settings, "WANDA_NOMAD_CACERT"),
        cert: Map.fetch!(settings, "WANDA_NOMAD_CLIENT_CERT"),
        key: Map.fetch!(settings, "WANDA_NOMAD_CLIENT_KEY")
      ],
      cli: System.get_env("WANDA_NOMAD_CLI", "/usr/local/bin/nomad")
    }
  end

  defp run(pool, session, name, args) do
    id = "c#{System.unique_integer([:positive])}"
    Tools.run(%{id: id, session: session, name: name, args: args}, fn _ -> :ok end, guests: pool)
  end

  defp shell(pool, session, command) do
    case run(pool, session, "shell", %{"command" => command}) do
      {_ok_or_error, %{"stdout" => stdout}} -> stdout
      {:error, message} -> flunk(message)
    end
  end

  for kernel <- String.split(System.get_env("WANDA_GUEST_KERNELS", "asterinas linux")) do
    test "two sessions on the #{kernel} kernel", context do
      pool = Module.concat(__MODULE__, unquote(kernel))
      options = [name: pool, kernel: unquote(kernel), cli: context.cli, nomad: context.nomad]
      start_supervised!({Guests, options}, id: :pool)
      one = "live-#{unquote(kernel)}-#{System.system_time()}-1"
      two = "live-#{unquote(kernel)}-#{System.system_time()}-2"

      on_exit(fn ->
        # This test's own pool has stopped by now.
        cleanup = Module.concat(pool, "Cleanup")
        {:ok, supervisor} = Guests.start_link(Keyword.put(options, :name, cleanup))
        for session <- [one, two], do: :ok = Guests.discard(cleanup, session)
        Supervisor.stop(supervisor)
      end)

      IO.puts(shell(pool, one, "uname -srm"))

      # A work tree, and processes, of its own.
      shell(pool, one, "echo one > mine && git init -q && git add mine")
      {:ok, _job} = run(pool, one, "job_start", %{"command" => "sleep 600"})
      assert shell(pool, two, "ls -A") == ""
      refute shell(pool, two, "ps -o args") =~ "sleep 600"

      # No network but the loopback, and nothing to change outside the tree and /tmp.
      # Asked of the kernel with `ip`: the Asterinas guest has no /proc/net to read.
      assert shell(pool, one, "/sbin/ip -o link | cut -d: -f2 | tr -d ' '") == "lo\n"

      assert shell(pool, one, "echo x > /usr/local/bin/wanda-executor || echo refused") ==
               "refused\n"

      assert shell(pool, one, "echo t > /tmp/t && cat /tmp/t") == "t\n"

      # A lost attachment: the files stay, what it ran does not.
      {:ok, guest} = Guests.ensure(pool, one)
      monitor = Process.monitor(guest)
      Process.exit(guest, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^guest, _reason}
      assert shell(pool, one, "cat mine") == "one\n"
      refute shell(pool, one, "ps -o args") =~ "sleep 600"

      # Discarded, a session's next guest is new.
      assert Guests.discard(pool, one) == :ok
      assert shell(pool, one, "ls -A") == ""
    end
  end
end
