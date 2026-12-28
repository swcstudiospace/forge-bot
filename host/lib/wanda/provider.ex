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
  as it arrives. `nudge` says that the last reply was empty. `{:error, :context_overflow}` says
  that the context does not fit the model: a host with a `window` compacts it and asks once more.
  A `summary` message is a model's or the host's account of removed rounds, and a `notice` is the
  host's: neither is the operator speaking.
  """
  @callback reply(
              context :: [map()],
              nudge :: boolean(),
              emit :: (term() -> :ok),
              opts :: term()
            ) :: {:ok, reply()} | {:error, :context_overflow | String.t()}

  @doc """
  Sums up the messages that compaction takes out of the context, in at most `max_bytes` bytes.
  Without it, or when it fails, the host writes a note of its own.
  """
  @callback summarise(messages :: [map()], max_bytes :: pos_integer(), opts :: term()) ::
              {:ok, String.t()} | {:error, String.t()}

  @optional_callbacks summarise: 3
end
