defmodule Dashboard.Source.Relay do
  @moduledoc """
  Serves the status document the runner host last pushed
  (`Dashboard.Relay.Inbox`), read at the time it arrived. Once no push has
  arrived for `Dashboard.Relay.stale_after/1` of the wait the host was told
  with the last one, the read fails with `{:no_push, received_at}`, so the
  page keeps the last picture and marks it stale; before the first push it
  fails with `:no_push_yet`.

  Options: `:inbox` (default `Dashboard.Relay.Inbox`) and `:now`.
  """

  @behaviour Dashboard.Source

  alias Dashboard.Relay
  alias Dashboard.Relay.Inbox

  @impl true
  def demo?, do: false

  @impl true
  def relay?, do: true

  @impl true
  def fetch(options) do
    inbox = Keyword.get(options, :inbox, Inbox)
    now = Keyword.get_lazy(options, :now, fn -> System.system_time(:second) end)

    case Inbox.latest(inbox) do
      nil ->
        {:error, :no_push_yet}

      %{status: status, received_at: at, next_push_seconds: next_push_seconds} ->
        if now - at <= Relay.stale_after(next_push_seconds),
          do: {:ok, status, at},
          else: {:error, {:no_push, at}}
    end
  end
end
