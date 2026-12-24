# Origin: wanda
defmodule Wanda.Hooks do
  @moduledoc "The hooks of a turn (SPEC section 5.1). A hook that fails stops what it guards."

  @doc "For `before_tool`, `call` is the call, and `{:cont, args}` rewrites its arguments."
  @callback invoke(
              point :: :before_model | :before_tool | :stop,
              call :: %{id: String.t(), name: String.t(), args: term()} | nil,
              opts :: term()
            ) :: :cont | :stop | {:cont, map()}
end
