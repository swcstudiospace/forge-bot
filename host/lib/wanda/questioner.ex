# Origin: wanda
defmodule Wanda.Questioner do
  @moduledoc """
  Who answers a question that the model puts to the operator with `clarify` (SPEC section 6.2). A
  question is not a permission: the answer is text that the model reads, and it allows nothing.

  `ask/2` runs in a process of its own and may take as long as the operator does. The process is
  killed when the turn is cancelled or a new message sets the question aside.
  """

  @type question :: %{
          id: String.t(),
          session: String.t(),
          question: String.t(),
          options: [String.t()]
        }

  @callback ask(question(), opts :: term()) :: {:ok, String.t()} | {:error, String.t()}
end
