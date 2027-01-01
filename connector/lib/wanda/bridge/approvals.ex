# Origin: wanda
defmodule Wanda.Bridge.Approvals do
  @moduledoc """
  The approver of a bridge: a call that the policy marks `ask` waits here until the owner allows or
  denies it.

  Nothing is kept on disk. A request lasts as long as the process that asks: when that one ends, as
  by a cancel or a time limit, the request is gone.

  Options: `name`.
  """

  use GenServer

  @behaviour Wanda.Approver

  @type entry :: %{required(String.t()) => String.t()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, nil, name: Keyword.fetch!(opts, :name))

  @doc "Registers the call and waits for the owner's answer."
  @impl Wanda.Approver
  def approve?(call, server), do: GenServer.call(server, {:ask, call}, :infinity)

  @doc "The calls that wait for an answer, the oldest first."
  @spec list(GenServer.server()) :: [entry()]
  def list(server), do: GenServer.call(server, :list, :infinity)

  @doc "Allows or denies a call that waits."
  @spec answer(GenServer.server(), term(), boolean()) :: :ok | {:error, String.t(), String.t()}
  def answer(server, approval, allow) when is_boolean(allow),
    do: GenServer.call(server, {:answer, approval, allow}, :infinity)

  @doc """
  Answers no to every call that waits, and says whether there was one. What the owner answers after
  it finds nothing to answer.
  """
  @spec expire(GenServer.server()) :: boolean()
  def expire(server), do: GenServer.call(server, :expire, :infinity)

  # The waiting requests, the oldest first.
  @impl GenServer
  def init(nil), do: {:ok, []}

  @impl GenServer
  def handle_call({:ask, call}, {asker, _tag} = from, waiting) do
    entry = %{
      "approval" => Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
      "name" => call.name,
      "args" => shown(call.args),
      "asked_at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    request = %{entry: entry, from: from, watch: Process.monitor(asker)}
    {:noreply, waiting ++ [request]}
  end

  def handle_call(:list, _from, waiting), do: {:reply, Enum.map(waiting, & &1.entry), waiting}

  def handle_call(:expire, _from, waiting) do
    for request <- waiting do
      Process.demonitor(request.watch, [:flush])
      GenServer.reply(request.from, false)
    end

    {:reply, waiting != [], []}
  end

  def handle_call({:answer, approval, allow}, _from, waiting) do
    case Enum.split_with(waiting, &(&1.entry["approval"] == approval)) do
      {[request], rest} ->
        Process.demonitor(request.watch, [:flush])
        GenServer.reply(request.from, allow)
        {:reply, :ok, rest}

      {[], _waiting} ->
        {:reply, {:error, "not_found", "no such approval: it may have timed out"}, waiting}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, watch, :process, _asker, _reason}, waiting),
    do: {:noreply, Enum.reject(waiting, &(&1.watch == watch))}

  # The arguments as the owner reads them: each on a line of its own, the shortest first, so that a
  # path or folder is not below a long text. Nothing is left out, as what is not shown could not be
  # approved. A value is written on one line: indenting a deeply nested one would make the text far
  # larger than the call.
  defp shown(args) do
    case Enum.map(args, fn {key, value} -> "  #{JSON.encode!(key)}: #{JSON.encode!(value)}" end) do
      [] -> "{}"
      lines -> "{\n" <> Enum.join(Enum.sort_by(lines, &{byte_size(&1), &1}), ",\n") <> "\n}"
    end
  end
end
