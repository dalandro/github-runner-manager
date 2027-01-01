defmodule Dashboard.GitHubWaiting.Client do
  @moduledoc """
  GET requests to GitHub's REST API with a token from a file, read for every
  request so a replaced token needs no restart. The token goes into the
  `authorization` header and nowhere else: no error carries it, and a redirect
  is not followed.
  """

  @timeout_ms 10_000

  @type error ::
          :no_token
          | :unreachable
          | :bad_reply
          | {:http, non_neg_integer(), String.t()}
          | {:rate_limited, non_neg_integer() | nil}

  @doc """
  `base` with no trailing slash. Raises unless it is https, or http to this
  machine: anything else would send the token in the clear.
  """
  @spec base_url!(String.t()) :: String.t()
  def base_url!(url) do
    # Rebuilt from its parts, so `HTTPS://` also gets the checked TLS below.
    case URI.parse(url) do
      %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil} = uri
      when host not in [nil, ""] ->
        uri |> URI.to_string() |> String.trim_trailing("/")

      %URI{scheme: "http", host: "127.0.0.1", userinfo: nil, query: nil, fragment: nil} = uri ->
        uri |> URI.to_string() |> String.trim_trailing("/")

      _other ->
        raise ArgumentError,
              "GRM_GITHUB_API_URL must be an https URL (http only to 127.0.0.1)"
    end
  end

  @doc "The decoded JSON at `path`. `{:rate_limited, at}` says when GitHub will answer again."
  @spec get(String.t(), Path.t(), String.t()) :: {:ok, term()} | {:error, error()}
  def get(base, token_file, path) do
    with {:ok, token} <- token(token_file), do: request(base, token, path)
  end

  # One line, in a file closed to other accounts, like the relay's push token.
  defp token(file) do
    with {:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o077) == 0 <-
           File.stat(file),
         {:ok, content} <- File.read(file),
         [line | _rest] = String.split(content, "\n"),
         true <- line =~ ~r/\A[A-Za-z0-9_.-]{20,}\z/ do
      {:ok, line}
    else
      _unusable -> {:error, :no_token}
    end
  end

  defp request(base, token, path) do
    headers = [
      {~c"authorization", String.to_charlist("Bearer " <> token)},
      {~c"accept", ~c"application/vnd.github+json"},
      {~c"x-github-api-version", ~c"2022-11-28"},
      {~c"user-agent", ~c"github-runner-manager"}
    ]

    http = [timeout: @timeout_ms, connect_timeout: 5_000, autoredirect: false] ++ tls(base)

    case :httpc.request(:get, {String.to_charlist(base <> path), headers}, http,
           body_format: :binary
         ) do
      {:ok, {{_version, 200, _phrase}, _headers, body}} -> decode(body)
      {:ok, {{_version, code, _phrase}, headers, _body}} -> {:error, refusal(code, headers, path)}
      {:error, _reason} -> {:error, :unreachable}
    end
  rescue
    # An exception could quote the headers, and so the token.
    _error -> {:error, :unreachable}
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, document} -> {:ok, document}
      {:error, _reason} -> {:error, :bad_reply}
    end
  end

  defp refusal(code, headers, path) when code in [403, 429] do
    headers = Map.new(headers, fn {name, value} -> {to_string(name), to_string(value)} end)

    cond do
      seconds = integer(headers["retry-after"]) ->
        {:rate_limited, System.system_time(:second) + seconds}

      code == 429 or headers["x-ratelimit-remaining"] == "0" ->
        {:rate_limited, integer(headers["x-ratelimit-reset"])}

      true ->
        {:http, code, path}
    end
  end

  defp refusal(code, _headers, path), do: {:http, code, path}

  defp integer(nil), do: nil

  defp integer(text) do
    case Integer.parse(text) do
      {number, ""} when number >= 0 -> number
      _other -> nil
    end
  end

  defp tls("https" <> _rest) do
    [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    ]
  end

  defp tls(_loopback), do: []
end
