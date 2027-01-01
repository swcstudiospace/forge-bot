# Origin: wanda
defmodule Wanda.Bridge.Provider do
  @moduledoc """
  The "model" of a bridged session. The reasoning happens outside, so a reply is only a reading of
  the context: an input that is still waited for asks for its call, and anything else ends the
  turn. A result is handed back to whoever waits for it on the way.
  """

  @behaviour Wanda.Provider

  alias Wanda.Bridge.Calls

  @impl true
  def reply(context, _nudge, _emit, calls) do
    newest = Enum.reverse(context)

    case newest do
      [%{"role" => "user", "id" => id, "content" => %{"call" => call}} | _earlier] ->
        if Calls.wanted?(calls, id),
          do: {:ok, %{stop: "tool_use", calls: [%{name: call["name"], args: call["args"]}]}},
          else: ended("not run: nobody waits for this call any more")

      [%{"role" => "tool"} = result | earlier] ->
        with %{"id" => id} <- Enum.find(earlier, &(&1["role"] == "user")),
             do: Calls.result(calls, id, result)

        ended("done")

      _other ->
        ended("done")
    end
  end

  # An empty reply would be nudged and then counted as a failure, so it always says something.
  defp ended(text), do: {:ok, %{stop: "end", text: text}}
end
