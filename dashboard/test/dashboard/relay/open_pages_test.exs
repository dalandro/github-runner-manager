defmodule Dashboard.Relay.OpenPagesTest do
  use ExUnit.Case, async: true

  alias Dashboard.Relay.OpenPages

  import Dashboard.Eventually

  setup context do
    pages = Module.concat(__MODULE__, "#{context.test}")
    start_supervised!({OpenPages, name: pages})
    %{pages: pages}
  end

  # A page's process: opens, says so, then lives until told to stop.
  defp open_page(pages) do
    test = self()

    page =
      spawn(fn ->
        :ok = OpenPages.open(pages)
        send(test, :opened)
        receive do: (:close -> :ok)
      end)

    assert_receive :opened
    page
  end

  test "none is open until a page opens", %{pages: pages} do
    refute OpenPages.any?(pages)

    open_page(pages)

    assert OpenPages.any?(pages)
  end

  test "a page counts while its process lives, and two pages close one by one",
       %{pages: pages} do
    first = open_page(pages)
    second = open_page(pages)

    send(first, :close)
    assert eventually(fn -> Registry.count(pages) == 1 end)
    assert OpenPages.any?(pages)

    Process.exit(second, :kill)
    assert eventually(fn -> not OpenPages.any?(pages) end)
  end
end
