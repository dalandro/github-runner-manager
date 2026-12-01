defmodule Dashboard.Eventually do
  @moduledoc """
  Waits for a check that turns true a moment later, such as a registry
  dropping a process that ended.
  """

  @doc "Whether `check` returns true within about a second, asking every 10 ms."
  @spec eventually((-> boolean()), non_neg_integer()) :: boolean()
  def eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(check, tries - 1)
    end
  end
end
