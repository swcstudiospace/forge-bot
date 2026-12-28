# Origin: wanda
defmodule Wanda.Host.Config do
  @moduledoc """
  What a `Wanda.Host` runs its sessions with: the options it was given, checked, and the names of
  its own processes. `Wanda.Host` says what each option means.
  """

  @enforce_keys [:name, :root, :core, :provider, :executor, :registry, :events, :sessions]
  defstruct @enforce_keys ++
              [
                work_tree: nil,
                system: "",
                window: nil,
                # The system prompt and the tool definitions as the journal holds them.
                definitions: nil,
                tools: [],
                ends_turn: MapSet.new(),
                max_model_calls: 50,
                max_journal_bytes: 268_435_456,
                approver: {Wanda.Host.Refuse, nil},
                questioner: {Wanda.Host.Silent, nil},
                policy: nil,
                hooks: {nil, nil},
                hook_points: [],
                max_failures: 5,
                stable_ms: 30_000,
                backoff: {250, 30_000},
                recover_every_ms: 200,
                recover_within_ms: 86_400_000,
                timeouts: %{
                  model: 600_000,
                  tool: 1_800_000,
                  hook: 60_000,
                  approval: 86_400_000,
                  question: 86_400_000
                },
                tap: &Wanda.Host.no_tap/3
              ]

  @type callback :: {module(), term()}
  @type timeouts :: %{
          model: timeout(),
          tool: timeout(),
          hook: timeout(),
          approval: timeout(),
          question: timeout()
        }

  @type t :: %__MODULE__{
          name: atom(),
          root: Path.t(),
          core: Wanda.Core.command(),
          provider: callback(),
          executor: callback(),
          registry: atom(),
          events: atom(),
          sessions: atom() | pid(),
          work_tree: Path.t() | nil,
          system: String.t(),
          window: pos_integer() | nil,
          definitions: %{required(String.t()) => term()} | nil,
          tools: [map()],
          ends_turn: MapSet.t(String.t()),
          max_model_calls: pos_integer(),
          max_journal_bytes: non_neg_integer(),
          approver: callback(),
          questioner: callback(),
          policy: callback() | nil,
          hooks: {module() | nil, term()},
          hook_points: [String.t()],
          max_failures: non_neg_integer(),
          stable_ms: non_neg_integer(),
          backoff: {non_neg_integer(), non_neg_integer()},
          recover_every_ms: non_neg_integer(),
          recover_within_ms: non_neg_integer(),
          timeouts: timeouts(),
          tap: (atom(), [map()], term() -> term())
        }

  @doc "The time limits of the tasks of a turn that the `timeouts` option changes."
  @spec default_timeouts() :: timeouts()
  def default_timeouts, do: __struct__().timeouts
end
