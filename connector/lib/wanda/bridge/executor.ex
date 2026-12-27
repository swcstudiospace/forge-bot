# Origin: wanda
defmodule Wanda.Bridge.Executor do
  @moduledoc """
  The guest tools as a bridge runs them.

  A result reaches its reader whole: what `read`, `search` or `list` would give past what a
  reader takes is asked for again with a smaller limit, so that `edit` never counts a line as
  shown that was cut off on the way. The output of a command is cut here, in its middle.

  Jobs belong to the bridge, not to one of its sessions, so that they can still be read and ended
  after a session is left for a new one. So does the guest: with `guests`, every call runs in the
  one guest of the bridge, and a new session makes no other.

  Git runs commands that its own folder names, outside any fence, so `edit` and `write` change
  nothing in a `.git` folder and go through no link that could lead into one.

  A command or a wait gets no more time than its call has left, as a wait for the owner's approval
  comes out of it.

  Its options are those of `Wanda.Executor.Guest`, `tree`, the work tree, and `ends`, an `:atomics`
  that holds when the running call's command must have ended, in monotonic milliseconds.
  """

  @behaviour Wanda.Executor

  alias Wanda.Executor.Guest, as: Tools

  @owner "bridge"
  # The text that one result may hold, and what one stream of a command keeps.
  @max_text 65_536
  @max_stream 61_440
  @cut "\n[... cut ...]\n"
  # The least time that a command or a wait is begun with.
  @least_ms 1_000

  @impl true
  def context(call, messages, opts), do: Tools.context(call, messages, opts)

  # Every call is made as the bridge's own, which is whose its jobs and its guest are.
  @impl true
  def run(call, emit, opts), do: owned(Map.put(call, :session, @owner), emit, opts)

  defp owned(%{name: name, args: args} = call, emit, opts)
       when name in ~w(read search list) and is_map(args),
       do: fitted(call, emit, opts)

  defp owned(%{name: name, args: args} = call, emit, opts)
       when name in ~w(shell job_wait) and is_map(args) do
    left = :atomics.get(Keyword.fetch!(opts, :ends), 1) - System.monotonic_time(:millisecond)

    if left < @least_ms do
      {:error, "not run: too little of the call's time was left for it"}
    else
      case Tools.run(%{call | args: within(args, left)}, emit, opts) do
        {outcome, content} when name == "shell" -> {outcome, cut(content)}
        result -> result
      end
    end
  end

  defp owned(%{name: name, args: %{"path" => path}} = call, emit, opts)
       when name in ~w(edit write) and is_binary(path) do
    if fenced?(Keyword.fetch!(opts, :tree), Path.split(path)),
      do: {:error, "a `.git` folder, and a path through a link, are not changed by this tool"},
      else: Tools.run(call, emit, opts)
  end

  defp owned(call, emit, opts), do: Tools.run(call, emit, opts)

  defp within(%{"timeout_ms" => timeout} = args, left) when is_integer(timeout),
    do: %{args | "timeout_ms" => min(timeout, left)}

  defp within(args, _left), do: args

  # A hard link needs no check: the guest writes a new file and renames it into place, which leaves
  # what the other name holds as it was.
  defp fenced?(tree, parts),
    do:
      ".git" in parts or
        parts
        |> Enum.scan(tree, &Path.join(&2, &1))
        |> Enum.any?(&match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1)))

  # Asks again for half as much until the text fits. One line or entry that does not fit by itself
  # is not given at all, so that nothing counts as shown that could be cut off on the way.
  defp fitted(%{name: name, args: args} = call, emit, opts) do
    case Tools.run(call, emit, opts) do
      {:ok, content} = result ->
        lines = count(name, content)

        cond do
          text_bytes(content) <= @max_text -> result
          lines > 1 -> fitted(%{call | args: Map.put(args, "limit", div(lines, 2))}, emit, opts)
          true -> {:error, "one line or entry of the result is too large to give whole"}
        end

      failed ->
        failed
    end
  end

  # How many lines or entries a result holds, which is what its `limit` counts.
  defp count("list", %{"entries" => entries}), do: length(entries)
  defp count("read", %{"content" => text}), do: newlines(text)

  defp count("search", %{"files" => files}),
    do: Enum.reduce(files, 0, &(count("read", &1) + &2))

  defp count(_name, _content), do: 0

  defp newlines(text), do: length(:binary.matches(text, "\n"))

  defp text_bytes(text) when is_binary(text), do: byte_size(text)
  defp text_bytes(list) when is_list(list), do: Enum.reduce(list, 0, &(text_bytes(&1) + &2))

  defp text_bytes(map) when is_map(map),
    do: Enum.reduce(map, 0, fn {_key, value}, bytes -> bytes + text_bytes(value) end)

  defp text_bytes(_other), do: 8

  defp cut(%{} = content) do
    Enum.reduce(~w(stdout stderr), content, fn stream, content ->
      case content do
        %{^stream => text} when is_binary(text) and byte_size(text) > @max_stream ->
          %{content | stream => middle_out(text)} |> Map.put("truncated", true)

        _short ->
          content
      end
    end)
  end

  defp cut(content), do: content

  # The start and the end of a command's output say the most.
  defp middle_out(text) do
    half = div(@max_stream - byte_size(@cut), 2)
    start = whole(binary_part(text, 0, half), :end)
    finish = whole(binary_part(text, byte_size(text) - half, half), :start)
    start <> @cut <> finish
  end

  # Drops the bytes of a character that the cut went through.
  defp whole(part, side, tries \\ 3) do
    cond do
      String.valid?(part) or tries == 0 or part == "" ->
        part

      side == :end ->
        whole(binary_part(part, 0, byte_size(part) - 1), side, tries - 1)

      true ->
        whole(binary_part(part, 1, byte_size(part) - 1), side, tries - 1)
    end
  end
end
