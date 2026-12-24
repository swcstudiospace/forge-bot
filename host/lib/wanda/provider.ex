# Origin: wanda
defmodule Wanda.Provider do
  @moduledoc "A model, as the host asks it for one reply."

  @typedoc "`stop` is `end`, `tool_use`, `length` or `other`."
  @type reply :: %{
          optional(:text) => String.t(),
          optional(:calls) => [%{name: String.t(), args: map()}],
          required(:stop) => String.t()
        }

  @doc """
  Asks for a reply to the context. It runs in a process of its own and calls `emit` with each delta
  as it arrives. `nudge` says that the last reply was empty.
  """
  @callback reply(
              context :: [map()],
              nudge :: boolean(),
              emit :: (term() -> :ok | {:error, :dropped}),
              opts :: term()
            ) :: {:ok, reply()} | {:error, String.t()}
end
