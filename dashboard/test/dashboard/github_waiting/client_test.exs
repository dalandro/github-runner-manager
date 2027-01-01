defmodule Dashboard.GitHubWaiting.ClientTest do
  use ExUnit.Case, async: true

  alias Dashboard.GitHubWaiting.Client

  # Stands in for GitHub: answers with whatever the path asks for, and reports
  # the request to the test.
  defmodule FakeGitHub do
    import Plug.Conn

    def init(test), do: test

    def call(conn, test) do
      send(test, {:asked, conn.request_path, get_req_header(conn, "authorization")})

      case conn.path_info do
        ["ok"] -> send_resp(conn, 200, ~s({"total_count": 0}))
        ["html"] -> send_resp(conn, 200, "<html>")
        ["limited"] -> conn |> limit("0", "1767270000") |> send_resp(403, "{}")
        ["slow-down"] -> conn |> put_resp_header("retry-after", "60") |> send_resp(429, "{}")
        ["forbidden"] -> conn |> limit("4000", "1767270000") |> send_resp(403, "{}")
        ["moved"] -> conn |> put_resp_header("location", "/ok") |> send_resp(302, "")
        _other -> send_resp(conn, 404, "{}")
      end
    end

    defp limit(conn, remaining, reset) do
      conn
      |> put_resp_header("x-ratelimit-remaining", remaining)
      |> put_resp_header("x-ratelimit-reset", reset)
    end
  end

  @token "invented_token_for_tests_only"

  setup do
    server =
      start_supervised!(
        {Bandit, plug: {FakeGitHub, self()}, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    directory = Path.join(System.tmp_dir!(), "grm-token-#{System.unique_integer([:positive])}")
    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    file = Path.join(directory, "token")
    File.write!(file, @token <> "\n")
    File.chmod!(file, 0o600)
    %{base: "http://127.0.0.1:#{port}", token_file: file}
  end

  test "sends the file's token and decodes the reply", %{base: base, token_file: file} do
    assert {:ok, %{"total_count" => 0}} = Client.get(base, file, "/ok")
    assert_received {:asked, "/ok", ["Bearer " <> @token]}
  end

  test "refusals are errors, and say when a rate limit ends", %{base: base, token_file: file} do
    assert {:error, {:http, 404, "/missing"}} = Client.get(base, file, "/missing")
    assert {:error, {:http, 403, "/forbidden"}} = Client.get(base, file, "/forbidden")
    assert {:error, :bad_reply} = Client.get(base, file, "/html")
    assert {:error, {:rate_limited, 1_767_270_000}} = Client.get(base, file, "/limited")
    assert {:error, {:rate_limited, until}} = Client.get(base, file, "/slow-down")
    assert_in_delta until, System.system_time(:second) + 60, 5
  end

  test "does not follow a redirect with the token", %{base: base, token_file: file} do
    assert {:error, {:http, 302, "/moved"}} = Client.get(base, file, "/moved")
    refute_received {:asked, "/ok", _token}
  end

  test "nobody listening is an error", %{token_file: file} do
    assert {:error, :unreachable} = Client.get("http://127.0.0.1:1", file, "/ok")
  end

  test "a token other accounts can read, or none, is never sent", %{base: base, token_file: file} do
    File.chmod!(file, 0o640)
    assert {:error, :no_token} = Client.get(base, file, "/ok")
    File.chmod!(file, 0o600)
    File.write!(file, "two words\n")
    assert {:error, :no_token} = Client.get(base, file, "/ok")
    assert {:error, :no_token} = Client.get(base, file <> "-missing", "/ok")
    refute_received {:asked, _path, _token}
  end

  test "the token only travels over https, or to this machine" do
    assert Client.base_url!("https://api.github.com/") == "https://api.github.com"
    assert Client.base_url!("https://git.example.com/api/v3") == "https://git.example.com/api/v3"
    assert Client.base_url!("HTTPS://git.example.com") == "https://git.example.com"
    assert Client.base_url!("http://127.0.0.1:4398") == "http://127.0.0.1:4398"

    for url <- ["http://api.github.com", "https://user@host", "api.github.com", "https://"] do
      assert_raise ArgumentError, fn -> Client.base_url!(url) end
    end
  end
end
