defmodule Dashboard.Relay.OpenPages do
  @moduledoc """
  The board pages open on a relay. A page's process opens itself once its
  live socket connects, so on a relay with a viewer password only a signed-in
  viewer counts, and is dropped when the process ends: the tab closed, the
  phone locked, the socket dropped. A `Registry`, because it drops a page by
  itself when the process ends.

  The reply to a push asks for the next one sooner while any page is open
  (`Dashboard.Relay.next_push_seconds/1`).
  """

  @doc "Options: `:name` (default `#{inspect(__MODULE__)}`)."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options) do
    name = Keyword.get(options, :name, __MODULE__)
    Supervisor.child_spec({Registry, keys: :duplicate, name: name}, id: name)
  end

  @doc "Counts the calling process as an open page until it ends."
  @spec open(Registry.registry()) :: :ok
  def open(pages \\ __MODULE__) do
    {:ok, _owner} = Registry.register(pages, :page, nil)
    :ok
  end

  @doc "Whether any page is open."
  @spec any?(Registry.registry()) :: boolean()
  def any?(pages \\ __MODULE__), do: Registry.count(pages) > 0
end
