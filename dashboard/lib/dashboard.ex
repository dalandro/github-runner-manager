defmodule Dashboard do
  @moduledoc """
  A read-only view of a host running github-runner-manager.

  `Dashboard.Poller` reads the host through a `Dashboard.Source`, parses the
  reading into a `Dashboard.Status`, and publishes `Dashboard.Snapshot`s or
  `{:read_at, fetched_at}` messages.
  The web layer needs only the functions below.
  """

  alias Dashboard.{GitHubWaiting, Poller, Snapshot}

  @doc "The latest snapshot."
  @spec snapshot() :: Snapshot.t()
  def snapshot, do: Poller.snapshot()

  @doc "What GitHub last said about the jobs it is holding, or `nil` when it is never asked."
  @spec github_waiting() :: GitHubWaiting.reading() | nil
  def github_waiting, do: GitHubWaiting.Poller.reading()

  @doc """
  Subscribes the caller to `{:snapshot, %Dashboard.Snapshot{}}`,
  `{:read_at, fetched_at}` and `{:github_waiting, reading}` messages.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Dashboard.PubSub, Poller.topic())
end
