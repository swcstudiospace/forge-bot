# Origin: wanda
defmodule Wanda.Executor.Guest.Declarations do
  @moduledoc """
  The tools as data: what the core needs of each (`name`, `class`, `decision`, `required`,
  `interruptible`) and what a model is told (`description`, `parameters` as a JSON schema).

  `job_kill` is of class `read` although it ends a process: plan mode runs only reads, and a job
  started before it must still be one the session can end. The guest ends only the session's own.
  """

  @decisions ~w(allow ask deny)

  @doc """
  A command and a job ask for approval unless `shell` says otherwise. A change to a file is allowed
  unless `edit` says otherwise: it stays in the work tree, but can change what a command that was
  approved goes on to do. No change under `.git` is made at all. Raises `ArgumentError` for an
  `edit` or `shell` that is not `allow`, `ask` or `deny`.
  """
  @spec all(keyword()) :: [map()]
  def all(opts) do
    edit = decision!(opts, :edit, "allow")
    shell = decision!(opts, :shell, "ask")

    [
      tool(
        "read",
        "read",
        "allow",
        "Shows numbered lines of a text file with the file's tag. Lines must be shown before " <>
          "edit can change them.",
        %{"path" => path(), "from" => integer("First line, from 1"), "limit" => integer("Lines")},
        ["path"]
      ),
      tool(
        "list",
        "read",
        "allow",
        "Lists a directory.",
        %{"path" => path(), "limit" => integer("Most entries")},
        []
      ),
      tool(
        "search",
        "read",
        "allow",
        "Finds lines that match a regular expression (RE2) in the files under a path. The lines " <>
          "it shows can be edited by their numbers and the file's tag.",
        %{
          "pattern" => text("Regular expression"),
          "path" => path(),
          "glob" =>
            text("Only files whose name, or path below `path` when it has a /, matches; ** spans"),
          "ignore_case" => %{"type" => "boolean"},
          "limit" => integer("Most matching lines")
        },
        ["pattern"]
      ),
      tool(
        "edit",
        "write",
        edit,
        "Changes a file that you have read. Give the tag and `edits`: {from, to, lines} " <>
          "replaces lines from to to with lines (an empty list deletes), {after, lines} adds " <>
          "them after a line (0 for the start). Numbers are those of the version with the tag. " <>
          "Or give `old` and `new` to replace one piece of text that is there once.",
        %{
          "path" => path(),
          "tag" => text("The tag of the version that the numbers are of"),
          "edits" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{
                "from" => integer("First line replaced"),
                "to" => integer("Last line replaced"),
                "after" => integer("Line to add after"),
                "lines" => %{"type" => "array", "items" => %{"type" => "string"}}
              },
              "required" => ["lines"]
            }
          },
          "old" => text("Text to replace"),
          "new" => text("What replaces it")
        },
        ["path"]
      ),
      tool(
        "write",
        "write",
        edit,
        "Makes a new file, or replaces a file whose every line you have been shown.",
        %{"path" => path(), "content" => text("The whole content")},
        ["path", "content"]
      ),
      tool(
        "shell",
        "execute",
        shell,
        "Runs a command with /bin/sh and waits for it. What it starts ends with it.",
        %{"command" => text("The command"), "cwd" => path(), "timeout_ms" => integer("Time")},
        ["command"]
      ),
      tool(
        "job_start",
        "execute",
        shell,
        "Starts a command that goes on after this call, for builds, tests and servers.",
        %{"command" => text("The command"), "cwd" => path(), "timeout_ms" => integer("Time")},
        ["command"]
      ),
      tool(
        "job_poll",
        "read",
        "allow",
        "Gives what a job has written since you last looked, and whether it has ended.",
        %{"job" => text("The job")},
        ["job"]
      ),
      "job_wait"
      |> tool(
        "read",
        "allow",
        "As job_poll, but waits for the job to end. The job goes on if the wait runs out.",
        %{"job" => text("The job"), "timeout_ms" => integer("Longest wait")},
        ["job"]
      )
      |> Map.put("interruptible", true),
      tool(
        "job_kill",
        "read",
        "allow",
        "Ends a job and everything that it started.",
        %{"job" => text("The job")},
        ["job"]
      )
    ]
  end

  # A decision that the core cannot read would end every turn that offers the tools.
  defp decision!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      decision when decision in @decisions ->
        decision

      other ->
        raise ArgumentError, "#{key} is allow, ask or deny, not #{inspect(other)}"
    end
  end

  defp tool(name, class, decision, description, properties, required) do
    %{
      "name" => name,
      "class" => class,
      "decision" => decision,
      "required" => required,
      "description" => description,
      "parameters" => %{"type" => "object", "properties" => properties, "required" => required}
    }
  end

  defp path, do: text("A path relative to the work tree")
  defp text(description), do: %{"type" => "string", "description" => description}
  defp integer(description), do: %{"type" => "integer", "description" => description}
end
