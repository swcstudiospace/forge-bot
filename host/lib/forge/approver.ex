# Origin: forge
defmodule Forge.Approver do
  @moduledoc "Who answers for a call that the policy marks `ask`. Anything but `true` refuses it."

  @callback approve?(call :: %{id: String.t(), name: String.t(), args: term()}, opts :: term()) ::
              boolean()
end
