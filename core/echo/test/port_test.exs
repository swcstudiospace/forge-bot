# Origin: wanda
defmodule Wanda.PortTest do
  @moduledoc "The host against the core binary: echo, refusals, exits and fuzzing."
  use ExUnit.Case, async: true

  alias Wanda.{CorePort, Envelope}

  @max CorePort.max_frame()
  @exit_truncated 2
  @exit_too_large 3
  @exit_protocol 4
  # The fuzz tests are the same on every run, so a failure can be run again.
  @seed {101, 202, 303}

  # A Rattle binary needs AVX2. Without it, it runs under QEMU's processor.
  defp command do
    core = Path.expand("core/main/wanda_core")

    if File.read!("/proc/cpuinfo") =~ ~r/\bavx2\b/,
      do: {core, []},
      else: {System.find_executable("qemu-x86_64"), ["-cpu", "max", core]}
  end

  defp start do
    {executable, args} = command()
    {:ok, port} = CorePort.open(executable, args)
    port
  end

  defp ask(port, payload) do
    :ok = CorePort.send_frame(port, payload)
    assert {:ok, answer} = CorePort.receive_frame(port, 30_000)
    answer
  end

  defp reason(answer) do
    assert {:ok, %{type: "error", body: %{"reason" => reason}}} = Envelope.decode(answer)
    reason
  end

  defp echo_frame(body, run_id \\ "r") do
    {:ok, frame} = Envelope.encode(%{seq: 7, type: "echo", run_id: run_id, body: body})
    frame
  end

  # An echo frame of exactly `size` bytes.
  defp frame_of(size) do
    empty = echo_frame(%{"text" => ""})
    frame = echo_frame(%{"text" => String.duplicate("a", size - byte_size(empty))})
    ^size = byte_size(frame)
    frame
  end

  test "echoes frames up to the largest, one after another" do
    port = start()

    for frame <- [echo_frame(%{}), frame_of(1_000_000), frame_of(@max), echo_frame(%{"n" => 1})] do
      assert ask(port, frame) == frame
    end
  end

  test "echoes a large frame of many values and of multi-byte text" do
    port = start()
    body = %{"rows" => for(n <- 1..20_000, do: [n, -n * 1.5, "é😀\n\"", true, nil, %{}])}
    frame = echo_frame(body)
    assert byte_size(frame) > 700_000
    assert ask(port, frame) == frame
  end

  test "names what is wrong with a frame and goes on" do
    port = start()

    for {payload, expected} <- [
          {"", "invalid_json"},
          {"{", "invalid_json"},
          {~s({"v":1} {}), "invalid_json"},
          {String.duplicate("[", 65) <> String.duplicate("]", 65), "invalid_json"},
          {<<?", 0xFF, ?">>, "invalid_json"},
          {"[]", "invalid_envelope"},
          {"{}", "invalid_envelope"},
          {~s({"v":1,"seq":0,"type":"echo","run_id":"r"}), "invalid_envelope"},
          {~s({"v":1,"seq":0,"type":"echo","run_id":"r","body":[]}), "invalid_envelope"},
          {~s({"v":1,"seq":0,"type":"echo","run_id":"r","body":{},"x":1}), "invalid_envelope"},
          {~s({"v":1,"seq":0,"seq":1,"type":"echo","run_id":"r","body":{}}), "invalid_envelope"},
          {~s({"v":1,"seq":1.0,"type":"echo","run_id":"r","body":{}}), "invalid_envelope"},
          {~s({"v":1,"seq":0,"type":"ec\\u0068o","run_id":"r","body":{}}), "invalid_envelope"},
          {~s({"\\u0076":1,"seq":0,"type":"echo","run_id":"r","body":{}}), "invalid_envelope"},
          {~s({"v":1,"seq":18446744073709551616,"type":"echo","run_id":"r","body":{}}),
           "invalid_envelope"}
        ] do
      assert {payload, reason(ask(port, payload))} == {payload, expected}
    end

    frame = echo_frame(%{})
    assert ask(port, frame) == frame
  end

  test "numbers its own frames and keeps the run id" do
    port = start()
    {:ok, frame} = Envelope.encode(%{seq: 0, type: "no.such", run_id: "a\\b\n", body: %{}})

    assert {:ok, %{seq: 0, run_id: "a\\b\n", body: %{"reason" => "unknown_type"}}} =
             Envelope.decode(ask(port, frame))

    assert {:ok, %{seq: 1}} = Envelope.decode(ask(port, frame))
  end

  test "ends on another protocol version, with the reason" do
    port = start()
    frame = ~s({"v":2,"seq":0,"type":"echo","run_id":"r","body":{}})
    assert reason(ask(port, frame)) == "unsupported_version"
    assert CorePort.receive_frame(port, 30_000) == {:error, {:exit, @exit_protocol}}
  end

  # The port would add its own length, so these two write their bytes through a shell's pipe.
  defp run_with_input(bytes) do
    {executable, args} = command()
    path = Path.join(System.tmp_dir!(), "input-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)

    try do
      System.cmd("sh", ["-c", ~s(exec "$@" < "$0"), path, executable | args], env: [])
    after
      File.rm!(path)
    end
  end

  test "ends on a length over the limit, with the reason" do
    {output, status} = run_with_input(<<@max + 1::32>>)
    assert status == @exit_too_large
    assert <<size::32, answer::binary-size(size)>> = output
    assert reason(answer) == "frame_too_large"
  end

  test "ends cleanly between frames and with a status inside one" do
    assert run_with_input("") == {"", 0}
    assert run_with_input(<<0, 0>>) == {"", @exit_truncated}
    assert run_with_input(<<10::32, "{}">>) == {"", @exit_truncated}
  end

  test "answers every frame of noise" do
    :rand.seed(:exsss, @seed)
    port = start()
    alphabet = ~c"{}[]\":,\\ \n0123456789.+-eEtrufalsnv"

    for round <- 1..2000 do
      size = :rand.uniform(200)

      payload =
        if rem(round, 2) == 0,
          do: :rand.bytes(size),
          else: for(_ <- 1..size, into: "", do: <<Enum.random(alphabet)>>)

      assert reason(ask(port, payload)) in ["invalid_json", "invalid_envelope"]
    end
  end

  # Elixir's own decoder is a second opinion on what is JSON.
  test "agrees with Elixir's decoder on damaged documents" do
    :rand.seed(:exsss, @seed)
    port = start()

    for _ <- 1..3000 do
      payload = damage(echo_frame(%{"a" => value(3)}))
      theirs = match?({:ok, _}, JSON.decode(payload))
      answer = ask(port, payload)

      ours =
        answer == payload or
          reason(answer) not in ["invalid_json", "unsupported_version"]

      cond do
        answer != payload and reason(answer) == "unsupported_version" ->
          flunk("the damage made another version: #{inspect(payload)}")

        theirs ->
          assert ours, "Elixir reads this and the core does not: #{inspect(payload)}"

        # A number too large for a float is JSON, which Elixir's decoder cannot hold.
        ours ->
          assert payload =~ ~r/[0-9][eE]/, "the core reads this: #{inspect(payload)}"

        true ->
          :ok
      end
    end
  end

  defp value(0), do: Enum.random([nil, true, false, 0, -12, 3.25, "", "x\u00e9\u2028\"\\", "😀"])

  defp value(depth) do
    case :rand.uniform(3) do
      1 -> for _ <- 1..:rand.uniform(4), do: value(depth - 1)
      2 -> for n <- 1..:rand.uniform(4), into: %{}, do: {"k#{n}", value(depth - 1)}
      3 -> value(0)
    end
  end

  # Changes the body and leaves the version field alone, so no damage can name another version.
  defp damage(frame) do
    [head, body] = :binary.split(frame, ~s("body":))
    at = :rand.uniform(byte_size(body)) - 1
    <<before::binary-size(^at), byte, rest::binary>> = body

    body =
      case :rand.uniform(4) do
        1 -> before <> rest
        2 -> before <> <<byte, byte>> <> rest
        3 -> before <> <<Enum.random(~c"{}[]\",:\\0e.- ")>> <> rest
        4 -> before <> <<:rand.uniform(256) - 1>> <> rest
      end

    head <> ~s("body":) <> body
  end
end
