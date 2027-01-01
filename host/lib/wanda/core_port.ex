# Origin: wanda
defmodule Wanda.CorePort do
  @moduledoc """
  The host's end of the pipe to one core process (SPEC section 4).

  Each frame is a 4-byte big-endian length and then that many bytes, which the BEAM's `packet: 4`
  option reads and writes. The process that opens a port owns it and receives its frames. The core
  is started with an empty environment.
  """

  @max_frame 1_048_576

  @doc "The largest payload of a frame, either way."
  @spec max_frame() :: pos_integer()
  def max_frame, do: @max_frame

  @doc "Starts a core. A `nil` executable is `Wanda.Core.command/1` finding no QEMU."
  @spec open(Path.t() | nil, [String.t()]) :: {:ok, port()} | {:error, term()}
  def open(executable, args \\ [])

  def open(nil, _args), do: {:error, :no_qemu}

  def open(executable, args) do
    options = [:binary, :exit_status, :use_stdio, packet: 4, args: args, env: unset_all()]
    {:ok, Port.open({:spawn_executable, executable}, options)}
  rescue
    error in ErlangError -> {:error, error.original}
  end

  @spec send_frame(port(), binary()) :: :ok | {:error, :frame_too_large | :closed}
  def send_frame(port, frame) when is_binary(frame) and byte_size(frame) <= @max_frame do
    true = Port.command(port, frame)
    :ok
  rescue
    ArgumentError -> {:error, :closed}
  end

  def send_frame(_port, frame) when is_binary(frame), do: {:error, :frame_too_large}

  @doc "The next frame from the core, or why there is none. `{:exit, status}` comes once."
  @spec receive_frame(port(), timeout()) ::
          {:ok, binary()} | {:error, :frame_too_large | :timeout | {:exit, non_neg_integer()}}
  def receive_frame(port, timeout \\ 5_000) do
    receive do
      {^port, {:data, frame}} when byte_size(frame) <= @max_frame -> {:ok, frame}
      {^port, {:data, _frame}} -> {:error, :frame_too_large}
      {^port, {:exit_status, status}} -> {:error, {:exit, status}}
    after
      timeout -> {:error, :timeout}
    end
  end

  @doc "Closes the pipe. The core then reads the end of its input and exits."
  @spec close(port()) :: :ok
  def close(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp unset_all, do: for({name, _value} <- System.get_env(), do: {to_charlist(name), false})
end
