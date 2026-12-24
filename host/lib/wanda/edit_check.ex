# Origin: wanda
defmodule Wanda.EditCheck do
  @moduledoc """
  Asks the core whether an edit may be applied (docs/PROTOCOL.md, `edit.check`). A core is started
  for the one question: the answer depends on nothing but what is asked.

  Spans are `{start, end}` in lines counted from 0, the end left out. A part must lie in one run
  of shown lines, so only the run that holds each part's first line, or the line before an
  insertion, is sent: the question stays small however many runs there are.
  """

  alias Wanda.{CorePort, Envelope}

  @timeout 30_000

  @type span :: {non_neg_integer(), non_neg_integer()}
  @type refusal :: {reason :: String.t(), edit :: non_neg_integer(), line :: non_neg_integer()}

  @spec check(Wanda.Core.command(), non_neg_integer(), [span()], [span()]) ::
          :ok | {:refused, refusal()} | {:error, term()}
  def check({executable, args}, lines, shown, edits) do
    body = %{"lines" => lines, "shown" => pairs(needed(shown, edits)), "edits" => pairs(edits)}

    with {:ok, frame} <-
           Envelope.encode(%{seq: 0, type: "edit.check", run_id: "edit", body: body}),
         {:ok, port} <- CorePort.open(executable, args) do
      try do
        with :ok <- CorePort.send_frame(port, frame),
             {:ok, payload} <- CorePort.receive_frame(port, @timeout),
             {:ok, answer} <- Envelope.decode(payload) do
          verdict(answer)
        end
      after
        CorePort.close(port)
      end
    end
  end

  defp needed(shown, edits) do
    edits
    |> Enum.map(fn
      {first, last} when first < last -> first
      {first, _last} -> max(first - 1, 0)
    end)
    |> Enum.map(fn line -> Enum.find(shown, fn {a, b} -> a <= line and line < b end) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp pairs(spans), do: Enum.map(spans, fn {first, last} -> [first, last] end)

  defp verdict(%{type: "edit.accepted"}), do: :ok

  defp verdict(%{type: "edit.refused", body: %{"reason" => why, "edit" => edit, "line" => line}}),
    do: {:refused, {why, edit, line}}

  defp verdict(_other), do: {:error, :unexpected_answer}
end
