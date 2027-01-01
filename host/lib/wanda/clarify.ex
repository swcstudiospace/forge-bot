# Origin: wanda
defmodule Wanda.Clarify do
  @moduledoc """
  `clarify`, the host's own tool: it puts a question to the operator (`Wanda.Questioner`). Add
  `declaration/0` to a host's `tools` to offer it. The executor never sees it.

  It changes nothing, so it runs in plan mode too, and a new message ends its wait.
  """

  @name "clarify"
  @max_question 4_096
  @max_options 10
  @max_option 512
  @max_answer 65_536

  @spec name() :: String.t()
  def name, do: @name

  @spec declaration() :: map()
  def declaration do
    %{
      "name" => @name,
      "class" => "read",
      "decision" => "allow",
      "interruptible" => true,
      "required" => ["question"],
      "description" =>
        "Asks the operator a question and waits for the answer. Use it when the task cannot go " <>
          "on without a choice that is theirs.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "question" => %{"type" => "string", "description" => "The question"},
          "options" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "Answers to offer"
          }
        },
        "required" => ["question"]
      }
    }
  end

  @doc "Puts the question of one call to the operator, and gives the call's content."
  @spec run(map(), String.t(), {module(), term()}) :: {:ok, map()} | {:error, String.t()}
  def run(%{id: id, args: args}, session, {module, opts}) do
    with {:ok, question, options} <- asked(args) do
      asked = %{id: id, session: session, question: question, options: options}

      case module.ask(asked, opts) do
        {:ok, answer} -> answered(answer)
        {:error, message} when is_binary(message) -> {:error, message}
        _other -> {:error, "there was no answer"}
      end
    end
  end

  defp asked(%{"question" => question} = args) do
    options = Map.get(args, "options", [])

    if text?(question, @max_question) and is_list(options) and
         length(options) <= @max_options and Enum.all?(options, &text?(&1, @max_option)),
       do: {:ok, question, options},
       else: refused()
  end

  defp asked(_args), do: refused()

  defp refused,
    do:
      {:error,
       "give a question of at most #{@max_question} bytes, and at most #{@max_options} options " <>
         "of at most #{@max_option} bytes each"}

  defp answered(""), do: {:error, "the operator gave an empty answer"}

  defp answered(answer) do
    if text?(answer, @max_answer),
      do: {:ok, %{"answer" => answer}},
      else: {:error, "the answer cannot be kept"}
  end

  defp text?(value, most),
    do: is_binary(value) and byte_size(value) in 1..most and String.valid?(value)
end
