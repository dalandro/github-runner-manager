defmodule Dashboard.GitHubWaiting.PollerTest do
  # Not async: readings go out on the one status topic.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Dashboard.GitHubWaiting.Poller

  @settings %{interval: 120_000, max_backoff: 900_000}

  setup do
    Dashboard.subscribe()
    :ok
  end

  defp start(count, options \\ []),
    do: start_supervised!({Poller, [count: count, name: :github_test] ++ options})

  test "publishes each count, and a failure replaces it" do
    {:ok, answers} =
      Agent.start_link(fn ->
        [{:ok, %{waiting: 5, uncounted: [], requests: 3}}, {:error, :unreachable}]
      end)

    count = fn ->
      Agent.get_and_update(answers, fn [next | rest] -> {next, rest ++ [next]} end)
    end

    log =
      capture_log(fn ->
        server = start(count)
        assert_receive {:github_waiting, {:ok, %{waiting: 5}, _at}}
        # The next count is two minutes away; ask for it at once.
        send(server, :count)
        assert_receive {:github_waiting, :unavailable}
        assert Poller.reading(server) == :unavailable
      end)

    assert log =~ "GitHub not asked: unreachable"
  end

  test "a count past its deadline, or one that crashes, is a failure; asking never waits" do
    capture_log(fn ->
      server = start(fn -> Process.sleep(:infinity) end, deadline: 50)
      assert Poller.reading(server) == :asking
      assert_receive {:github_waiting, :unavailable}
      stop_supervised!(Poller)

      start(fn -> raise "broken" end)
      assert_receive {:github_waiting, :unavailable}
    end)
  end

  test "logs each reason once, and the next one when it changes" do
    {:ok, answers} =
      Agent.start_link(fn ->
        [{:error, :no_token}, {:error, :no_token}, {:error, {:http, 401, "/runs"}}]
      end)

    log =
      capture_log(fn ->
        server = start(fn -> Agent.get_and_update(answers, &{hd(&1), tl(&1)}) end)
        assert_receive {:github_waiting, :unavailable}

        for _again <- 1..2 do
          send(server, :count)
          assert_receive {:github_waiting, :unavailable}
        end
      end)

    assert [_before, _after] = String.split(log, "not a one-line token")
    assert log =~ "it refused the token"
  end

  test "a refusal is logged without the token" do
    token = "invented_token_for_tests_only"
    file = Path.join(System.tmp_dir!(), "grm-token-#{System.unique_integer([:positive])}")
    File.write!(file, token <> "\n")
    File.chmod!(file, 0o600)
    on_exit(fn -> File.rm!(file) end)

    refuse = fn conn, _options -> Plug.Conn.send_resp(conn, 404, "{}") end
    options = [plug: refuse, ip: :loopback, port: 0, startup_log: false]
    {:ok, {_address, port}} = ThousandIsland.listener_info(start_supervised!({Bandit, options}))

    settings = [
      api_url: "http://127.0.0.1:#{port}",
      token_file: file,
      runners: ["first garden/fern 1 self-hosted"]
    ]

    log =
      capture_log(fn ->
        start(Poller.options(settings)[:count])
        assert_receive {:github_waiting, :unavailable}
      end)

    assert log =~ "HTTP 404 for /repos/garden/fern/actions/runs"
    refute log =~ token
  end

  test "switched off, there is no reading" do
    assert Poller.reading(:no_such_poller) == nil
  end

  describe "delay/4" do
    test "stays at two minutes, and below 2,000 requests an hour when a count takes many" do
      assert Poller.delay(@settings, {:ok, %{requests: 26}}, 0, 0) == 120_000
      assert Poller.delay(@settings, {:ok, %{requests: 150}}, 0, 0) == 270_000
    end

    test "failures double it up to fifteen minutes" do
      assert Poller.delay(@settings, {:error, :unreachable}, 1, 0) == 240_000
      assert Poller.delay(@settings, {:error, :unreachable}, 9, 0) == 900_000
    end

    test "waits out a rate limit, however long" do
      assert Poller.delay(@settings, {:error, {:rate_limited, 1_800}}, 1, 0) == 1_801_000
      assert Poller.delay(@settings, {:error, {:rate_limited, 7_200}}, 1, 0) == 7_201_000
      # Anything a timer cannot hold would stop the poller.
      assert Poller.delay(@settings, {:error, {:rate_limited, 9_999_999_999}}, 1, 0) ==
               4_294_967_295

      assert Poller.delay(@settings, {:error, {:rate_limited, nil}}, 1, 0) == 240_000
    end
  end

  test "the settings become a count that fails without a token, naming no secret" do
    options =
      Poller.options(
        api_url: "http://127.0.0.1:1",
        token_file: "/nonexistent/token",
        runners: ["first garden/fern 1 self-hosted"]
      )

    assert {:error, :no_token} = options[:count].()
  end
end
