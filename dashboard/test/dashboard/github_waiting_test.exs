defmodule Dashboard.GitHubWaitingTest do
  use ExUnit.Case, async: true

  alias Dashboard.GitHubWaiting

  @runners ["first garden/fern 1 self-hosted,linux", "second Garden/Fern 1 self-hosted,gpu"]
  @implied ["self-hosted", "linux", "x64"]

  describe "count/3" do
    test "counts queued jobs once when one runner has all their labels" do
      jobs = [
        job(41, "queued", ["SELF-HOSTED", "gpu"]),
        job(42, "queued", ["self-hosted", "gpu", "emulator"]),
        job(43, "queued", ["ubuntu-latest"]),
        job(44, "in_progress", ["self-hosted"]),
        job(45, "queued", ["self-hosted", "X64"])
      ]

      # The run is listed twice: it moved from queued to in progress meanwhile.
      get = fn
        "/repos/garden/fern/actions/runs/17/jobs?per_page=100&page=1" ->
          page("jobs", jobs)

        "/repos/garden/fern/actions/runs?per_page=100&page=1&status=" <> _status ->
          page("workflow_runs", [%{"id" => 17}])
      end

      assert {:ok, %{waiting: 2, uncounted: [], requests: 3}} =
               GitHubWaiting.count(@runners, @implied, get)
    end

    test "a failed request or a list over one page is never an empty queue" do
      failing = fn _path -> {:error, :unreachable} end
      assert {:error, :unreachable} = GitHubWaiting.count(@runners, @implied, failing)

      partial = fn _path -> {:ok, %{"workflow_runs" => [], "total_count" => 12}} end
      assert {:error, :incomplete} = GitHubWaiting.count(@runners, @implied, partial)

      other = fn _path -> {:ok, %{"message" => "hello"}} end
      assert {:error, :bad_reply} = GitHubWaiting.count(@runners, @implied, other)
    end

    test "stops before asking for more runs than its budget" do
      get = fn "/repos/garden/fern/actions/runs?" <> query ->
        offset = if query =~ "in_progress", do: 100, else: 0
        page("workflow_runs", for(id <- 1..100, do: %{"id" => offset + id}))
      end

      assert {:error, :too_many_runs} = GitHubWaiting.count(@runners, @implied, get)
    end

    test "asks nothing when the repositories alone pass its budget" do
      get = fn path -> flunk("asked for #{path}") end
      runners = for number <- 1..76, do: "r#{number} garden/plot-#{number} 1 self-hosted"
      assert {:error, :too_many_repositories} = GitHubWaiting.count(runners, @implied, get)
    end

    test "no runners is an error, not an empty queue" do
      get = fn path -> flunk("asked for #{path}") end
      assert {:error, :no_runners} = GitHubWaiting.count([], @implied, get)
    end

    test "a runner without labels is named as not counted, never counted as 0" do
      get = fn "/repos/garden/fern/actions/runs?" <> _query -> page("workflow_runs", []) end
      runners = ["plain garden/moss 1" | @runners]

      assert {:ok, %{waiting: 0, uncounted: ["plain"], requests: 2}} =
               GitHubWaiting.count(runners, @implied, get)

      get = fn path -> flunk("asked for #{path}") end

      assert {:ok, %{waiting: nil, uncounted: ["plain"], requests: 0}} =
               GitHubWaiting.count(["plain garden/moss 1"], @implied, get)
    end

    test "a runner line without owner/repository is an error, not a request" do
      get = fn path -> flunk("asked for #{path}") end

      for line <- ["x fern 1", "x fern 1 self-hosted"],
          do: assert({:error, {:bad_runner, ^line}} = GitHubWaiting.count([line], @implied, get))
    end
  end

  test "current/2 stops trusting a count after ten minutes" do
    reading = {:ok, %{waiting: 5, uncounted: ["plain"], requests: 3}, 1_000}

    assert GitHubWaiting.current(reading, 1_600) ==
             %{waiting: 5, uncounted: ["plain"], age: 600}

    assert GitHubWaiting.current(reading, 1_601) == :unavailable
    assert GitHubWaiting.current(:unavailable, 1_000) == :unavailable
    assert GitHubWaiting.current(nil, 1_000) == nil
  end

  defp job(id, status, labels), do: %{"id" => id, "status" => status, "labels" => labels}

  defp page(key, entries), do: {:ok, %{key => entries, "total_count" => length(entries)}}
end
