# Origin: wanda
defmodule Wanda.FormatTest do
  use ExUnit.Case, async: true

  @files Path.wildcard("**/*.{ex,exs}") |> Enum.reject(&String.starts_with?(&1, "external/"))

  test "there is something to check" do
    refute Enum.empty?(@files)
  end

  for file <- @files do
    test "#{file} is formatted" do
      source = File.read!(unquote(file))
      formatted = IO.iodata_to_binary([Code.format_string!(source), ?\n])
      assert source == formatted, "#{unquote(file)} is not formatted as `mix format` would"
    end
  end
end
