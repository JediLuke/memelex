defmodule Memelex.Environment.NoMachinePathsTest do
  use ExUnit.Case, async: true

  # Merlinex M-334: memelex's code names no one's home directory. Where a
  # memex, a checkout or a model lives is the caller's or the config's
  # business. Comments may still show an example.
  @lib Path.expand("../../lib", __DIR__)

  test "no line of code under lib names /home/jedi or a ~/ path" do
    offenders =
      for file <- Path.wildcard(Path.join(@lib, "**/*.{ex,exs}")),
          {line, n} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          not String.starts_with?(String.trim_leading(line), "#"),
          String.contains?(line, ["/home/jedi", "\"~/"]),
          do: "#{Path.relative_to(file, @lib)}:#{n}: #{String.trim(line)}"

    assert offenders == []
  end

  test "Mistral7B takes its model from config and crashes without it" do
    assert Application.fetch_env(:memelex, :mistral_7b_model) == :error

    assert_raise ArgumentError, ~r/mistral_7b_model/, fn ->
      Memelex.NxModels.Mistral7B.serving()
    end
  end
end
