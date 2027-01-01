defmodule Dashboard.RuntimeConfigTest do
  # Not async: the settings come from the process environment.
  use ExUnit.Case, async: false

  @token_file "/invented/token"

  defp settings(source) do
    environment = %{
      "GRM_DASHBOARD_SOURCE" => source,
      "GRM_STATUS_COMMAND" => "/invented/grm-status",
      "GRM_GITHUB_TOKEN_FILE" => @token_file,
      # Unset: the caller's own endpoint must not reach the test.
      "GRM_GITHUB_API_URL" => nil,
      "GRM_GITHUB_RUNNERS" => "one garden/fern 1 self-hosted\ntwo garden/moss 1 gpu\n"
    }

    before = Map.new(environment, fn {name, _value} -> {name, System.get_env(name)} end)
    on_exit(fn -> System.put_env(before) end)
    System.put_env(environment)

    "config/runtime.exs" |> Config.Reader.read!(env: :prod) |> Keyword.fetch!(:dashboard)
  end

  test "a token file makes the host's own dashboard ask GitHub" do
    assert settings("command")[:github_waiting] == [
             token_file: @token_file,
             api_url: "https://api.github.com",
             runners: ["one garden/fern 1 self-hosted", "two garden/moss 1 gpu"]
           ]
  end

  test "the demo and a relay never ask, however they are started" do
    refute Keyword.has_key?(settings("demo"), :github_waiting)
    refute Keyword.has_key?(settings("relay"), :github_waiting)
  end
end
