# Origin: wanda
defmodule Wanda.Core do
  @moduledoc """
  One core process, driven in lockstep (docs/PROTOCOL.md).

  An event is sent with an `echo` behind it, which the core answers in any state. The frames before
  the echo are all the effects of that event, so the host knows what each event led to.
  """

  alias Wanda.{CorePort, Envelope}

  @enforce_keys [:port, :run_id]
  defstruct [:port, :run_id, seq: 0]

  @type t :: %__MODULE__{port: port(), run_id: String.t(), seq: non_neg_integer()}
  @type command :: {Path.t() | nil, [String.t()]}
  @type effect :: %{type: String.t(), body: map()}

  @timeout 30_000

  @doc """
  The command that runs the core binary. A Rattle binary needs AVX2; without it, it runs under
  QEMU's processor. The executable is `nil` if QEMU is needed and not found, which `Wanda.Host`
  refuses at start.
  """
  @spec command(Path.t()) :: command()
  def command(binary) do
    case File.read("/proc/cpuinfo") do
      {:ok, info} ->
        if info =~ ~r/\bavx2\b/,
          do: {binary, []},
          else: {System.find_executable("qemu-x86_64"), ["-cpu", "max", binary]}

      {:error, _reason} ->
        {binary, []}
    end
  end

  @spec open(command(), String.t()) :: {:ok, t()} | {:error, term()}
  def open({executable, args}, run_id) do
    with {:ok, port} <- CorePort.open(executable, args) do
      {:ok, %__MODULE__{port: port, run_id: run_id}}
    end
  end

  @spec step(t(), String.t(), map()) :: {:ok, [effect()], t()} | {:error, term()}
  def step(%__MODULE__{} = core, type, body) do
    deadline = System.monotonic_time(:millisecond) + @timeout

    with {:ok, event} <- frame(core, core.seq, type, body),
         {:ok, probe} <- frame(core, core.seq + 1, "echo", %{"probe" => core.seq}),
         :ok <- send_before(core.port, event, deadline),
         :ok <- send_before(core.port, probe, deadline),
         {:ok, effects} <- collect(core.port, probe, [], deadline) do
      {:ok, effects, %{core | seq: core.seq + 2}}
    end
  end

  # The deadline bounds the sends themselves, not only the check before them:
  # Port.command/2 can block on a full stdout buffer while the core is wedged,
  # so each send runs in a helper killed when the remaining budget runs out.
  defp send_before(port, frame, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      ref = make_ref()
      parent = self()
      pid = spawn(fn -> send(parent, {ref, CorePort.send_frame(port, frame)}) end)
      monitor = Process.monitor(pid)

      receive do
        {^ref, result} ->
          Process.demonitor(monitor, [:flush])
          result

        {:DOWN, ^monitor, :process, _pid, _reason} ->
          {:error, :closed}
      after
        remaining ->
          Process.exit(pid, :kill)
          Process.demonitor(monitor, [:flush])
          {:error, :timeout}
      end
    end
  end

  @spec close(t()) :: :ok
  def close(%__MODULE__{port: port}), do: CorePort.close(port)

  defp frame(core, seq, type, body),
    do: Envelope.encode(%{seq: seq, type: type, run_id: core.run_id, body: body})

  # One deadline for the whole step: each frame does not get a fresh @timeout.
  defp collect(port, probe, effects, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case CorePort.receive_frame(port, remaining) do
        {:ok, ^probe} ->
          {:ok, Enum.reverse(effects)}

        {:ok, payload} ->
          with {:ok, %{type: type, body: body}} <- Envelope.decode(payload) do
            collect(port, probe, [%{type: type, body: body} | effects], deadline)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end
end
