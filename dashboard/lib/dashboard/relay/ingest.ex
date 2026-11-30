defmodule Dashboard.Relay.Ingest do
  @moduledoc """
  The two decisions about a push, as pure functions: may this request push
  (`authorize/2`), and does its document replace the last one (`accept/4`).
  `DashboardWeb.IngestController` wires them to the request and
  `Dashboard.Relay.Inbox`.
  """

  alias Dashboard.Status

  @typedoc """
  The latest accepted push, when it arrived (epoch seconds), and how many
  seconds the host was told to wait before the next.
  """
  @type latest :: %{
          status: Status.t(),
          received_at: non_neg_integer(),
          next_push_seconds: pos_integer()
        }

  # After this long without an accepted push, an older document is taken as
  # the host's clock having stepped back, not as a replay.
  @clock_step_seconds 600

  @doc """
  `:ok` when the request carries exactly one `Authorization: Bearer <token>`
  header and the token is one of `tokens`. Digests of equal length are
  compared, against every token, so the time taken says nothing about which
  token matched or how long the tokens are.
  """
  @spec authorize([String.t()], [String.t()]) :: :ok | {:error, :unauthorized}
  def authorize([header], tokens) do
    with [scheme, token] <- String.split(header, " ", parts: 2),
         "bearer" <- String.downcase(scheme, :ascii),
         true <- token != "" and known?(token, tokens) do
      :ok
    else
      _refused -> {:error, :unauthorized}
    end
  end

  def authorize(_headers, _tokens), do: {:error, :unauthorized}

  defp known?(token, tokens) do
    digest = :crypto.hash(:sha256, token)

    Enum.reduce(tokens, false, fn known, found? ->
      Plug.Crypto.secure_compare(:crypto.hash(:sha256, known), digest) or found?
    end)
  end

  @doc """
  The new latest push, received at `now` with the host told to push again in
  `next_push_seconds`, or `{:error, :older}` when the document was generated
  before the last accepted one (a replay, or pushes overtaking each other).
  An older document is accepted once the last push is over ten minutes old:
  the host's clock may have stepped back.
  """
  @spec accept(latest() | nil, Status.t(), non_neg_integer(), pos_integer()) ::
          {:ok, latest()} | {:error, :older}
  def accept(%{status: last, received_at: at}, %Status{} = status, now, _next_push_seconds)
      when status.generated_at < last.generated_at and now - at <= @clock_step_seconds,
      do: {:error, :older}

  def accept(_latest, %Status{} = status, now, next_push_seconds),
    do: {:ok, %{status: status, received_at: now, next_push_seconds: next_push_seconds}}
end
