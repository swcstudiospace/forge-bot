# Origin: forge
defmodule Forge.Envelope do
  @moduledoc """
  The envelope of a frame: `v`, `seq`, `type`, `run_id` and `body` (docs/PROTOCOL.md).
  """

  @version 1
  @max_run_id 128
  @max_seq 0xFFFF_FFFF_FFFF_FFFF

  @type t :: %{seq: non_neg_integer(), type: String.t(), run_id: String.t(), body: map()}

  @doc "One frame's payload. Fails on what the core would refuse for its shape or size."
  @spec encode(t()) :: {:ok, binary()} | {:error, :invalid_envelope | :frame_too_large}
  def encode(%{seq: seq, type: type, run_id: run_id, body: body})
      when is_integer(seq) and seq >= 0 and seq <= @max_seq and is_binary(type) and
             is_binary(run_id) and is_map(body) do
    with {:ok, type_json} <- json(type),
         {:ok, run_id_json} <- json(run_id),
         {:ok, body_json} <- json(body),
         # The type may not need an escape, and the limit is on `run_id` as written.
         true <- type_json == ~s("#{type}"),
         true <- byte_size(run_id_json) - 2 <= @max_run_id do
      frame =
        ~s({"v":#{@version},"seq":#{seq},"type":#{type_json},"run_id":#{run_id_json},"body":#{body_json}})

      if byte_size(frame) <= Forge.CorePort.max_frame(),
        do: {:ok, frame},
        else: {:error, :frame_too_large}
    else
      _refused -> {:error, :invalid_envelope}
    end
  end

  def encode(_envelope), do: {:error, :invalid_envelope}

  # A term with no JSON form, such as a tuple or bytes that are not UTF-8, makes the encoder raise.
  defp json(term) do
    {:ok, JSON.encode!(term)}
  rescue
    _error -> :error
  end

  @doc "Reads a frame's payload."
  @spec decode(binary()) :: {:ok, t()} | {:error, :invalid_json | :invalid_envelope}
  def decode(payload) when is_binary(payload) do
    case JSON.decode(payload) do
      {:ok,
       %{"v" => @version, "seq" => seq, "type" => type, "run_id" => run_id, "body" => body} = map}
      when map_size(map) == 5 and is_integer(seq) and seq >= 0 and is_binary(type) and
             is_binary(run_id) and is_map(body) ->
        {:ok, %{seq: seq, type: type, run_id: run_id, body: body}}

      {:ok, _other} ->
        {:error, :invalid_envelope}

      {:error, _reason} ->
        {:error, :invalid_json}
    end
  end
end
