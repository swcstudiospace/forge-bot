# Origin: wanda
defmodule Wanda.CorePortTest do
  use ExUnit.Case, async: true

  alias Wanda.{CorePort, Envelope}

  # `cat` writes back the bytes it reads, so it answers every frame with the same frame. It stands
  # in for a core, so this test needs no Rattle compiler. core/echo tests the real one.
  defp stand_in do
    {:ok, port} = CorePort.open(System.find_executable("cat"))
    port
  end

  test "frames come back whole, up to the largest" do
    port = stand_in()

    for size <- [0, 1, 4096, CorePort.max_frame()] do
      frame = :binary.copy("x", size)
      assert CorePort.send_frame(port, frame) == :ok
      assert CorePort.receive_frame(port) == {:ok, frame}
    end

    assert CorePort.close(port) == :ok
  end

  test "a frame over the limit is refused before it is sent" do
    port = stand_in()
    frame = :binary.copy("x", CorePort.max_frame() + 1)
    assert CorePort.send_frame(port, frame) == {:error, :frame_too_large}
    assert CorePort.receive_frame(port, 100) == {:error, :timeout}
  end

  test "the exit of the core is reported with its status" do
    {:ok, port} = CorePort.open(System.find_executable("sh"), ["-c", "exit 7"])
    assert CorePort.receive_frame(port) == {:error, {:exit, 7}}
    assert CorePort.send_frame(port, "late") == {:error, :closed}
  end

  test "the core is given an empty environment" do
    System.put_env("WANDA_TEST_SECRET", "not for the core")
    # The shell's own answer is framed by hand: a length of 2 and then two bytes.
    script = ~s(printf '\\000\\000\\000\\002%s' "${WANDA_TEST_SECRET:-no}")
    {:ok, port} = CorePort.open(System.find_executable("sh"), ["-c", script])
    assert CorePort.receive_frame(port) == {:ok, "no"}
  end

  test "a program that cannot be started is an error" do
    assert {:error, _reason} = CorePort.open("/nonexistent/wanda_core")
    # What `Wanda.Core.command/1` gives where QEMU is needed and missing.
    assert CorePort.open(nil, []) == {:error, :no_qemu}
  end

  test "an envelope survives a round trip" do
    envelope = %{seq: 3, type: "echo", run_id: "run-1", body: %{"text" => "héllo 😀"}}
    assert {:ok, payload} = Envelope.encode(envelope)
    assert Envelope.decode(payload) == {:ok, envelope}
  end

  test "an envelope the core would refuse is not written" do
    good = %{seq: 0, type: "echo", run_id: "r", body: %{}}

    for bad <- [
          %{good | seq: -1},
          %{good | seq: 0x1_0000_0000_0000_0000},
          %{good | type: "ec\"ho"},
          %{good | run_id: String.duplicate("r", 129)},
          %{good | body: []},
          %{good | run_id: <<0xFF>>},
          %{good | body: %{"pair" => {1, 2}}}
        ] do
      assert Envelope.encode(bad) == {:error, :invalid_envelope}
    end

    big = %{good | body: %{"text" => String.duplicate("a", CorePort.max_frame())}}
    assert Envelope.encode(big) == {:error, :frame_too_large}
  end

  test "a payload that is no envelope is an error" do
    assert Envelope.decode("{") == {:error, :invalid_json}

    for payload <- [
          "[]",
          ~s({"v":2,"seq":0,"type":"echo","run_id":"r","body":{}}),
          ~s({"v":1,"seq":0,"type":"echo","run_id":"r","body":{},"extra":1}),
          ~s({"v":1,"seq":-1,"type":"echo","run_id":"r","body":{}})
        ] do
      assert Envelope.decode(payload) == {:error, :invalid_envelope}
    end
  end
end
