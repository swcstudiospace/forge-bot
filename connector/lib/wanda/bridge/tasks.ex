# Origin: wanda
defmodule Wanda.Bridge.Tasks do
  @moduledoc """
  The task inbox of a bridge: a creator leaves tasks, the model takes them and reports, and the
  creator reads the report.

  A task is one JSON file in `.tasks` under the bridge's state directory, durable before the change
  is answered. The dot keeps the folder apart from the sessions there. Only so many tasks may be
  open, and only the newest finished ones are kept, each with its session's journal.

  Options: `name` and `root` (the bridge's state directory).
  """

  use GenServer

  require Logger

  @max_title_bytes 200
  @max_source_bytes 100
  @max_text_bytes 65_536
  # Tasks that are queued or taken.
  @max_open 100
  @max_finished 100

  @open ~w(queued taken)
  @finished ~w(done failed)

  @type task :: %{required(String.t()) => String.t() | nil}
  @type error :: {:error, String.t(), String.t()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    root = Keyword.fetch!(opts, :root)
    GenServer.start_link(__MODULE__, root, name: Keyword.fetch!(opts, :name))
  end

  @doc "Queues a task from `title`, `instructions` and, where given, `source`."
  @spec create(GenServer.server(), term()) :: {:ok, task()} | error()
  def create(server, attrs), do: GenServer.call(server, {:create, attrs}, :infinity)

  @spec get(GenServer.server(), term()) :: {:ok, task()} | error()
  def get(server, id), do: GenServer.call(server, {:get, id}, :infinity)

  @doc "The summaries of the tasks, the newest first."
  @spec list(GenServer.server()) :: [task()]
  def list(server), do: GenServer.call(server, :list, :infinity)

  @doc "Marks a queued task as taken. One that is taken already stays as it is."
  @spec take(GenServer.server(), term()) :: {:ok, task()} | error()
  def take(server, id), do: GenServer.call(server, {:take, id}, :infinity)

  @doc ~s(Finishes a taken task as `"done"` or `"failed"`. The same report again changes nothing.)
  @spec report(GenServer.server(), term(), term(), term()) :: {:ok, task()} | error()
  def report(server, id, status, report),
    do: GenServer.call(server, {:report, id, status, report}, :infinity)

  @impl true
  def init(root) do
    dir = Path.join(root, ".tasks")

    with :ok <- File.mkdir_p(dir),
         :ok <- sync_dir(root),
         {:ok, entries} <- File.ls(dir) do
      tasks = Enum.reduce(entries, %{}, &load(dir, &1, &2))
      {:ok, prune(%{root: root, dir: dir, tasks: tasks})}
    else
      {:error, reason} -> {:stop, {:tasks, dir, reason}}
    end
  end

  @impl true
  def handle_call({:create, attrs}, _from, state) do
    with {:ok, fields} <- fields(attrs),
         :ok <- room(state) do
      task =
        Map.merge(fields, %{
          "id" => Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
          "status" => "queued",
          "report" => nil,
          "created_at" => timestamp(),
          "taken_at" => nil,
          "finished_at" => nil
        })

      save(state, task)
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:get, id}, _from, state), do: {:reply, fetch(state, id), state}

  def handle_call(:list, _from, state) do
    summaries =
      state.tasks
      |> Map.values()
      |> Enum.sort_by(&{&1["created_at"], &1["id"]}, :desc)
      |> Enum.map(&Map.take(&1, ~w(id title source status created_at)))

    {:reply, summaries, state}
  end

  def handle_call({:take, id}, _from, state) do
    case fetch(state, id) do
      {:ok, %{"status" => "queued"} = task} ->
        save(state, %{task | "status" => "taken", "taken_at" => timestamp()})

      {:ok, %{"status" => "taken"} = task} ->
        {:reply, {:ok, task}, state}

      {:ok, _finished} ->
        {:reply, {:error, "refused", "the task is finished"}, state}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:report, id, status, report}, _from, state) do
    with :ok <- outcome(status, report),
         {:ok, task} <- fetch(state, id) do
      finish(state, task, status, report)
    else
      error -> {:reply, error, state}
    end
  end

  defp finish(state, %{"status" => "taken"} = task, status, report) do
    done = %{task | "status" => status, "report" => report, "finished_at" => timestamp()}
    save(state, done)
  end

  defp finish(state, %{"status" => status, "report" => report} = task, status, report)
       when status in @finished,
       do: {:reply, {:ok, task}, state}

  defp finish(state, %{"status" => "queued"}, _status, _report),
    do: {:reply, {:error, "refused", "take the task first"}, state}

  defp finish(state, _finished, _status, _report),
    do: {:reply, {:error, "refused", "the task is finished"}, state}

  defp fetch(state, id) do
    case Map.fetch(state.tasks, id) do
      {:ok, task} -> {:ok, task}
      :error -> {:error, "not_found", "there is no such task"}
    end
  end

  defp room(state) do
    if Enum.count(state.tasks, fn {_id, task} -> task["status"] in @open end) < @max_open,
      do: :ok,
      else: {:error, "refused", "too many tasks are open"}
  end

  # The fields that a creator gives, checked.
  defp fields(%{} = attrs) do
    title = attrs["title"]
    instructions = attrs["instructions"]
    source = attrs["source"] || ""

    with :ok <- text("title", title, 1, @max_title_bytes),
         :ok <- text("instructions", instructions, 1, @max_text_bytes),
         :ok <- text("source", source, 0, @max_source_bytes) do
      {:ok, %{"title" => title, "instructions" => instructions, "source" => source}}
    end
  end

  defp fields(_other), do: {:error, "invalid", "a task is an object"}

  defp outcome(status, report) when status in @finished,
    do: text("report", report, 0, @max_text_bytes)

  defp outcome(_status, _report), do: {:error, "invalid", "status must be done or failed"}

  defp text(field, value, least, most) do
    if is_binary(value) and byte_size(value) >= least and byte_size(value) <= most and
         String.valid?(value),
       do: :ok,
       else: {:error, "invalid", "#{field} must be #{least} to #{most} bytes of UTF-8 text"}
  end

  # Fixed width, so that the text sorts as the time does.
  defp timestamp, do: DateTime.to_iso8601(DateTime.utc_now())

  # Writes the task and answers with it. One that cannot be written is not changed.
  defp save(state, %{"id" => id} = task) do
    case write(state.dir, id, JSON.encode!(task)) do
      :ok ->
        {:reply, {:ok, task}, prune(%{state | tasks: Map.put(state.tasks, id, task)})}

      {:error, reason} ->
        Logger.error("task #{id} cannot be saved: #{inspect(reason)}")
        {:reply, {:error, "refused", "the task cannot be saved (#{inspect(reason)})"}, state}
    end
  end

  # The file is whole before it takes its name, and the name is durable once the directory is.
  defp write(dir, id, bytes) do
    file = Path.join(dir, id <> ".json")
    draft = file <> ".tmp"

    with :ok <- write_synced(draft, bytes),
         :ok <- File.rename(draft, file) do
      sync_dir(dir)
    end
  end

  defp write_synced(file, bytes) do
    with {:ok, fd} <- :file.open(file, [:write, :raw, :binary]) do
      result = with :ok <- :file.write(fd, bytes), do: :file.sync(fd)
      _ = :file.close(fd)
      result
    end
  end

  defp sync_dir(dir) do
    with {:ok, fd} <- :file.open(dir, [:read, :raw, :directory]) do
      result = :file.sync(fd)
      _ = :file.close(fd)
      result
    end
  end

  # Adds the task of one entry of the folder. A draft that a stop left behind is removed, and a
  # file that does not hold its task is left where it is, for the owner to look at.
  defp load(dir, entry, tasks) do
    file = Path.join(dir, entry)

    case Regex.run(~r/\A([0-9a-f]{16})\.json(\.tmp)?\z/, entry) do
      [_all, _id, _draft] ->
        _ = File.rm(file)
        tasks

      [_all, id] ->
        read(file, id, tasks)

      nil ->
        tasks
    end
  end

  defp read(file, id, tasks) do
    with {:ok, bytes} <- File.read(file),
         {:ok, task} <- JSON.decode(bytes),
         true <- task?(task, id) do
      Map.put(tasks, id, task)
    else
      _corrupt ->
        Logger.warning("task file #{file} does not hold a task: it is left out")
        tasks
    end
  end

  defp task?(
         %{
           "id" => id,
           "title" => title,
           "instructions" => instructions,
           "source" => source,
           "status" => status,
           "report" => _,
           "created_at" => created_at,
           "taken_at" => _,
           "finished_at" => _
         },
         id
       ) do
    Enum.all?([title, instructions, source, created_at], &is_binary/1) and
      (status in @open or status in @finished)
  end

  defp task?(_other, _id), do: false

  # Removes the finished tasks past the newest ones. The journal goes first, so that a stop in
  # between leaves the file, and the next start removes both.
  defp prune(state) do
    old =
      state.tasks
      |> Map.values()
      |> Enum.filter(&(&1["status"] in @finished))
      |> Enum.sort_by(&{&1["finished_at"], &1["id"]}, :desc)
      |> Enum.drop(@max_finished)

    Enum.reduce(old, state, &remove/2)
  end

  defp remove(%{"id" => id}, state) do
    with {:ok, _removed} <- File.rm_rf(Path.join(state.root, "task-" <> id)),
         :ok <- File.rm(Path.join(state.dir, id <> ".json")) do
      %{state | tasks: Map.delete(state.tasks, id)}
    else
      # Kept, and tried again when the next task changes.
      _failed -> state
    end
  end
end
