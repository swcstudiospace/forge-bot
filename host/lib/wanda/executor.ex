# Origin: wanda
defmodule Wanda.Executor do
  @moduledoc "Where tool calls run. The host runs no command itself (SPEC section 3.1)."

  @doc """
  Runs one call and gives its content, which must have a JSON form. It runs in a process of its
  own, and calls `emit` from that process with each piece of output as it arrives, which the
  session's subscribers get as `{:output, call_id, output}`. A call that may be interrupted
  receives `{:wanda_interrupt, id}` and then answers as soon as it can. A call that is cancelled
  has its process killed. The call of `run/3` also has `:session`, the id of the session that makes
  it.
  """
  @callback run(
              call :: %{id: String.t(), name: String.t(), args: term()},
              emit :: (term() -> :ok),
              opts :: term()
            ) :: {:ok, term()} | {:error, term()}

  @doc """
  What one call needs from the model's context, which is oldest first and ends with the reply that
  asked for the call. It runs in the call's task before `run/3`, and what it gives is the call's
  `:context`. It must only read. If it fails, the call fails and `run/3` is not called.
  """
  @callback context(call :: map(), messages :: [map()], opts :: term()) :: term()

  @optional_callbacks context: 3
end
