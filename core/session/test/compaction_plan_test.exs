# Origin: wanda
defmodule Wanda.CompactionPlanTest do
  @moduledoc """
  The compaction planner of the real core (`compact.plan`, docs/PROTOCOL.md) over a few thousand
  seeded shapes. Whatever the ladder picks, rounds stay whole, so no call is parted from its
  results; the first round is never cut, the newest is never dropped, and a plan only shrinks.
  """
  use ExUnit.Case, async: true

  alias Wanda.Core

  @moduletag timeout: 280_000

  @cases 3_000
  @stub 128
  @trim 512

  test "a plan keeps rounds whole, spares the newest and only shrinks" do
    :rand.seed(:exsss, {12, 5, 2026})
    {:ok, core} = Core.open(Core.command(Path.expand("core/main/wanda_core")), "run-1")

    {core, seen} =
      Enum.reduce(1..@cases, {core, %{}}, fn number, {core, seen} ->
        question = question()
        {plan, core} = ask(core, question)
        {again, core} = ask(core, question)

        case broken(question, plan, again) do
          [] ->
            {core, count(seen, question, plan)}

          rules ->
            flunk("""
            case #{number} breaks: #{Enum.join(rules, "; ")}
            question: #{inspect(question, limit: :infinity)}
            plan: #{inspect(plan, limit: :infinity)}
            again: #{inspect(again, limit: :infinity)}
            """)
        end
      end)

    Core.close(core)

    # The shapes reach every step of the ladder, so none of the rules above held for want of a plan.
    for step <- [:empty, :drop, :trim, :cut, :newest, :overflow] do
      assert Map.get(seen, step, 0) > 100, "too few plans with #{step}: #{inspect(seen)}"
    end
  end

  defp ask(core, question) do
    assert {:ok, [%{type: "compact.planned", body: plan}], core} =
             Core.step(core, "compact.plan", question)

    {plan, core}
  end

  # The rules that a plan breaks, by name.
  defp broken(question, plan, again) do
    repeated = if again == plan, do: [], else: ["the same question gives the same answer"]

    case malformed(length(question["messages"]), plan) do
      [] -> repeated ++ unsound(question, plan)
      rules -> repeated ++ rules
    end
  end

  defp malformed(
         count,
         %{"drop" => drop, "trim" => trim, "cut" => cut, "budget" => budget} = plan
       )
       when map_size(plan) == 4 do
    failed([
      {"drop holds ascending indices of messages", indices?(drop, count)},
      {"trim holds ascending indices of messages", indices?(trim, count)},
      {"cut is empty or a range of messages", range?(cut, count)},
      {"budget is a size", is_integer(budget) and budget >= 0}
    ])
  end

  defp malformed(_count, _plan), do: ["the answer holds drop, trim, cut and budget"]

  defp indices?(list, count) do
    is_list(list) and Enum.all?(list, &(is_integer(&1) and &1 >= 0 and &1 < count)) and
      list == list |> Enum.sort() |> Enum.dedup()
  end

  defp range?([], _count), do: true

  defp range?([from, to], count),
    do: is_integer(from) and is_integer(to) and from >= 0 and from < to and to <= count

  defp range?(_cut, _count), do: false

  defp unsound(question, %{"drop" => drop, "trim" => trim, "cut" => cut, "budget" => budget}) do
    %{"window" => window, "prefix" => prefix, "overflow" => overflow, "messages" => messages} =
      question

    kinds = Enum.map(messages, &hd/1)
    starts = round_starts(kinds)
    newest = List.last(starts)
    # The end of the first round.
    head_end = Enum.at(starts, 1, length(kinds))
    dropped = MapSet.new(drop)
    trimmed = MapSet.new(trim)

    inside? =
      case cut do
        [] -> fn _index -> false end
        [from, to] -> &(&1 >= from and &1 < to)
      end

    indexed = Enum.with_index(messages, fn [kind, tokens], index -> {index, kind, tokens} end)
    total = prefix + Enum.sum_by(indexed, fn {_index, _kind, tokens} -> tokens end)

    left =
      prefix + budget +
        Enum.sum_by(indexed, fn {index, _kind, tokens} ->
          cond do
            inside?.(index) -> 0
            index in dropped -> @stub
            index in trimmed -> @trim
            true -> tokens
          end
        end)

    under? = not overflow and total <= window - div(window, 5)
    planned? = drop != [] or trim != [] or cut != []

    failed([
      {"no index is both dropped and trimmed", MapSet.disjoint?(dropped, trimmed)},
      {"drop and trim hold no index inside the cut", not Enum.any?(drop ++ trim, inside?)},
      {"only tool results are dropped",
       Enum.all?(indexed, fn {index, kind, _tokens} ->
         index not in dropped or kind in ["t", "x"]
       end)},
      {"nothing of the newest round is dropped", Enum.all?(drop, &(&1 < newest))},
      {"only what is over STUB is dropped",
       Enum.all?(indexed, fn {index, _kind, tokens} ->
         index not in dropped or tokens > @stub
       end)},
      {"only replies are trimmed, and results of the newest round",
       Enum.all?(indexed, fn {index, kind, _tokens} ->
         index not in trimmed or kind == "a" or (kind in ["t", "x"] and index >= newest)
       end)},
      {"only what is over TRIM is trimmed",
       Enum.all?(indexed, fn {index, _kind, tokens} ->
         index not in trimmed or tokens > @trim
       end)},
      {"the cut starts where the first round ends", cut == [] or hd(cut) == head_end},
      {"the cut ends where a round starts, no later than the newest",
       cut == [] or (List.last(cut) in starts and List.last(cut) <= newest)},
      {"the budget is that of the cut",
       budget == if(cut == [], do: 0, else: min(div(window, 10), 8_192))},
      {"nothing is planned under the trigger without overflow", not (under? and planned?)},
      {"a plan strictly shrinks the total", not planned? or left < total},
      {"useless results before the newest round go",
       under? or
         Enum.all?(indexed, fn {index, kind, tokens} ->
           kind != "x" or index >= newest or tokens <= @stub or index in dropped or
             inside?.(index)
         end)},
      {"the newest round is trimmed while the rest is too big",
       not (overflow or left > window) or
         Enum.all?(indexed, fn {index, kind, tokens} ->
           index < newest or kind not in ["a", "t", "x"] or tokens <= @trim or index in trimmed
         end)}
    ])
  end

  defp failed(rules), do: for({rule, false} <- rules, do: rule)

  # A round starts at the first message, at input or a summary that follows neither, and at a reply
  # that follows a result or a reply.
  defp round_starts(kinds) do
    kinds
    |> Enum.zip([nil | kinds])
    |> Enum.with_index()
    |> Enum.filter(fn {{kind, before}, index} -> index == 0 or starts?(kind, before) end)
    |> Enum.map(fn {_pair, index} -> index end)
  end

  defp starts?(kind, before) when kind in ["u", "s"], do: before not in ["u", "s"]
  defp starts?("a", before), do: before in ["t", "x", "a"]
  defp starts?(_result, _before), do: false

  defp count(seen, %{"overflow" => overflow, "messages" => messages}, plan) do
    newest = messages |> Enum.map(&hd/1) |> round_starts() |> List.last()

    [
      empty: plan["drop"] == [] and plan["trim"] == [] and plan["cut"] == [],
      drop: plan["drop"] != [],
      trim: plan["trim"] != [],
      cut: plan["cut"] != [],
      newest: Enum.any?(plan["trim"], &(&1 >= newest)),
      overflow: overflow
    ]
    |> Enum.reduce(seen, fn
      {step, true}, seen -> Map.update(seen, step, 1, &(&1 + 1))
      {_step, false}, seen -> seen
    end)
  end

  # Windows run from far too tight for the messages to four times their size, with many near the
  # trigger.
  defp question do
    messages = Enum.flat_map(1..Enum.random(1..12), fn _turn -> turn() end)
    prefix = Enum.random([0, Enum.random(1..3_000)])
    total = prefix + Enum.sum_by(messages, &List.last/1)

    percent =
      Enum.random([
        Enum.random(5..60),
        Enum.random(60..110),
        Enum.random(110..140),
        Enum.random(140..400)
      ])

    %{
      "window" => min(max(div(total * percent, 100), 1), 100_000_000),
      "prefix" => prefix,
      "overflow" => Enum.random(1..5) == 1,
      "messages" => messages
    }
  end

  # Sometimes a summary, then input, then replies, each with up to four results.
  defp turn do
    summary = if Enum.random(1..10) == 1, do: [["s", size()]], else: []
    inputs = for _input <- 1..Enum.random([1, 1, 1, 2, 3]), do: ["u", size()]
    replies = for _reply <- 1..Enum.random(0..5)//1, message <- reply(), do: message
    summary ++ inputs ++ replies
  end

  defp reply do
    results =
      for _result <- 1..Enum.random(0..4)//1, do: [Enum.random(["t", "t", "t", "x"]), size()]

    [["a", size()] | results]
  end

  defp size do
    Enum.random([
      Enum.random(1..127),
      Enum.random([127, 128, 129, 511, 512, 513]),
      Enum.random(129..511),
      Enum.random(513..1_500),
      Enum.random(1_500..20_000)
    ])
  end
end
