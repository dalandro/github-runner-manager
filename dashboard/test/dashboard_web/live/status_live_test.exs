defmodule DashboardWeb.StatusLiveTest do
  # Not async: the page reads the one poller registered as Dashboard.Poller.
  use DashboardWeb.ConnCase, async: false

  alias Dashboard.{Fixtures, Poller, Snapshot, StubSource}
  alias Dashboard.Relay.{Inbox, OpenPages}

  import Dashboard.Eventually

  # Starts the poller the page reads, with a scripted first result, and waits
  # until that result is in. The long interval keeps it quiet afterwards; tests
  # publish later snapshots themselves.
  defp start_poller(source) do
    Dashboard.subscribe()
    start_supervised!({Poller, source: source, interval: 3_600_000, max_backoff: 3_600_000})
    assert_receive {:snapshot, %Snapshot{} = snapshot}
    snapshot
  end

  defp stub(result) do
    {:ok, script} = StubSource.start_link([result])
    {StubSource, script: script}
  end

  defp publish(snapshot) do
    Phoenix.PubSub.broadcast(Dashboard.PubSub, Poller.topic(), {:snapshot, snapshot})
  end

  describe "a reading taken now" do
    # The demo moved to the clock, each job on the host for its recorded time.
    # `replay/2` adds the clock's place in the demo's ten-minute cycle; taking it
    # off first keeps the estimates from depending on when the test runs.
    setup do
      now = System.system_time(:second)
      recorded = Fixtures.status()
      recorded = %{recorded | generated_at: recorded.generated_at - rem(now, 600)}
      status = Dashboard.Source.Demo.replay(recorded, now)
      %{snapshot: start_poller(stub({:ok, status}))}
    end

    test "each running job shows progress against its usual duration", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#runner-mobile-app .estimate-on_track", "min left")
      assert has_element?(view, "#runner-mobile-app svg.estimate-track rect.estimate-fill")
      assert has_element?(view, "#runner-web-app .estimate-over", "over expected")

      assert has_element?(
               view,
               ~s(#runner-web-app svg.estimate-track rect.estimate-fill[width="100%"])
             )

      assert has_element?(view, "#runner-data-pipeline .estimate-no_estimate", "2 of 3 runs")
      refute has_element?(view, "#runner-data-pipeline svg.estimate-track")
    end

    test "a job's view states what it is expected to take and from how many runs", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#job-38 dd", "about 25 min")
      assert has_element?(view, "#job-38 dd", "median of the last 10 runs")
      assert has_element?(view, "#job-38 .estimate-on_track", "min left")
      assert has_element?(view, "#job-41 .estimate-over", "over expected")
      assert has_element?(view, "#job-42 dd", "no estimate yet: 2 of 3 runs")
      assert has_element?(view, "#job-43 dd", "no estimate yet")
    end
  end

  describe "a job whose time on the host is unknown" do
    setup do
      status =
        Fixtures.status(fn document ->
          update_in(document, ["slots", "records", Access.at(0)], fn record ->
            record |> Map.put("since", nil) |> put_in(["job", "queued_at"], nil)
          end)
        end)

      %{snapshot: start_poller(stub({:ok, status}))}
    end

    test "states the expected time once, with no progress", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#job-38 dd", "about 25 min")
      refute has_element?(view, "#job-38 .estimate")

      assert has_element?(
               view,
               "#runner-mobile-app .estimate-no_progress",
               "usually about 25 min"
             )
    end
  end

  describe "a normal reading" do
    setup do
      %{snapshot: start_poller(stub({:ok, Fixtures.status()}))}
    end

    test "leads with one verdict, then runners, slots, waiting and the gate", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/")

      assert html =~ "Runner host"
      refute has_element?(view, "#demo-badge")
      refute has_element?(view, "#relay-footer")

      assert has_element?(view, "#verdict.verdict-attention", "1 runner down: legacy-tools")
      assert has_element?(view, "#verdict", "2 jobs waiting for slot units")

      assert has_element?(
               view,
               "#verdict",
               "1 job waiting for the device, held by org/mobile-app"
             )

      assert has_element?(view, "#strip-runners", "5 / 8 busy")
      assert has_element?(view, "#strip-runners", "1 down")
      assert has_element?(view, "#strip-slots", "5 / 6 units")
      assert has_element?(view, "#strip-waiting", "3 waiting")
      refute has_element?(view, ".tile")

      assert has_element?(view, "#disk-available", "721 GiB")
      assert has_element?(view, "#disk-available", "Free on the runners' disk")
      assert has_element?(view, "#disk-available", "minimum 30 GiB")
      refute has_element?(view, "#disk-available .meter-problem")
      assert has_element?(view, "#gate", "Heavy steps may start")
      refute has_element?(view, "#gate.gate-warn")
      refute has_element?(view, "#quiet")

      # Only the headline is announced; the details count up every second.
      assert has_element?(view, "#verdict [role=status] .verdict-headline")
      refute has_element?(view, "#verdict[role=status]")

      assert has_element?(view, "#runner-mobile-app", "Running")
      assert has_element?(view, "#runner-mobile-app", "has the device")
      assert has_element?(view, "#runner-tablet-app", "Waiting for device")
      assert has_element?(view, "#idle-runners", "2 idle: docs-site, infra-tools")
      refute has_element?(view, "#runner-docs-site")
      assert has_element?(view, "#runner-legacy-tools", "Down")

      assert has_element?(view, "#device-lock", "e2e-android")

      assert has_element?(
               view,
               "#device-lock .watchdog",
               "No leftover process is holding the device: the job above is its proper holder."
             )

      assert has_element?(view, "#device-lock .watchdog", "only reports it and stops nothing")
      assert has_element?(view, "#events li", "org/api")
    end

    test "each busy runner and queued job says what it runs, busy runners first", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#runners li:nth-child(1)#runner-mobile-app", "e2e-android")
      assert has_element?(view, "#runner-mobile-app", "#57 Keep drafts while offline")
      assert has_element?(view, "#runners li:nth-child(2)#runner-web-app", "build")
      assert has_element?(view, "#runner-web-app", "main")
      refute has_element?(view, "#runner-web-app", "org/web-app")

      assert has_element?(view, "#queue li:nth-child(1)", "test")

      assert has_element?(
               view,
               "#queue li:nth-child(1)",
               "#212 Skip rows that arrive after the cut-off"
             )
    end

    test "an unlisted worker shows its job before the idle runners", %{
      conn: conn,
      snapshot: snapshot
    } do
      status =
        Fixtures.status(fn document ->
          update_in(
            document["runners"],
            &Enum.reject(&1, fn runner -> runner["name"] == "mobile-app" end)
          )
        end)

      {:ok, view, _html} = live(conn, ~p"/")
      publish(%{snapshot | status: status})

      assert has_element?(view, "#worker-51120", "e2e-android")
      assert has_element?(view, "#worker-51120", "#57 Keep drafts while offline")
      assert has_element?(view, "#unlisted-workers + #idle-runners:last-child")
    end

    test "an unlisted worker's row says when its job waits for the device", %{
      conn: conn,
      snapshot: snapshot
    } do
      status =
        Fixtures.status(fn document ->
          Map.update!(document, "runners", fn runners ->
            Enum.reject(runners, &(&1["name"] in ["tablet-app", "web-app"]))
          end)
        end)

      {:ok, view, _html} = live(conn, ~p"/")
      publish(%{snapshot | status: status})

      assert has_element?(view, "#worker-52291 .state-parked", "Waiting for device")
      assert has_element?(view, "#worker-52877 .state-running", "Running")
    end

    test "a runner not named after its repository keeps the repository", %{
      conn: conn,
      snapshot: snapshot
    } do
      status =
        Fixtures.status(fn document ->
          update_in(document, ["runners", Access.at(0)], &Map.put(&1, "name", "phone-lab"))
        end)

      {:ok, view, _html} = live(conn, ~p"/")
      publish(%{snapshot | status: status})

      assert has_element?(view, "#runner-phone-lab", "org/mobile-app")
      assert has_element?(view, "#runner-phone-lab", "e2e-android")
    end

    test "a job nothing is known about shows its repository", %{conn: conn, snapshot: snapshot} do
      unknown = &Map.new(&1, fn {key, _value} -> {key, if(key == "recent_durations", do: [])} end)

      status =
        Fixtures.status(fn document ->
          update_in(document, ["slots", "records", Access.all(), "job"], unknown)
        end)

      {:ok, view, _html} = live(conn, ~p"/")
      publish(%{snapshot | status: status})

      assert has_element?(view, "#runner-mobile-app", "org/mobile-app")
      assert has_element?(view, "#queue li:nth-child(1)", "org/data-pipeline")
      refute has_element?(view, "#queue li:nth-child(1)", "test")
      refute has_element?(view, "#queue li:nth-child(1)", "#212")
    end

    test "lists the queue with what each job needs, and says its order", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#tile-queue", "2 waiting")
      assert has_element?(view, "#queue header", "returning jobs first, then by ticket")

      assert has_element?(
               view,
               "#queue-priority",
               "A repository given priority can enter earlier"
             )

      assert has_element?(view, "#queue li:nth-child(1)", "org/data-pipeline")
      assert has_element?(view, "#queue li:nth-child(1)", "needs 2 units")
      assert has_element?(view, "#queue li:nth-child(2)", "org/api")
      assert has_element?(view, "#runner-tablet-app", "Waiting for device")
    end

    test "the slot bar includes every holder, but the list only includes jobs missing from runner rows",
         %{conn: conn, snapshot: snapshot} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#slots .pool[aria-label^='5 of 6 units in use']")
      assert has_element?(view, "#slots .pool + .pool-key", "Solid and striped")
      refute has_element?(view, "#slots .row")
      refute has_element?(view, "#slots", "No job holds units")

      status =
        Fixtures.status(fn document ->
          document
          |> Map.update!("runners", fn runners ->
            Enum.reject(runners, &(&1["name"] in ["web-app", "tablet-app"]))
          end)
          # web-app's and tablet-app's jobs run outside any runner.
          |> Map.update!("workers", fn workers ->
            Enum.reject(workers, &(&1["pid"] in [52_877, 52_291]))
          end)
        end)

      publish(%{snapshot | status: status})

      assert has_element?(view, "#slots .pool .cell-held-a:nth-child(3)")
      assert has_element?(view, "#slots .pool .cell-held-b:nth-child(5)")
      assert has_element?(view, "#slots .pool .cell-free:nth-child(6)")
      refute has_element?(view, ~s(#slots button[popovertarget="job-38"]))
      assert has_element?(view, ~s(#slots button[popovertarget="job-41"]))
      assert has_element?(view, "#slots .swatch.cell-held-b")
      assert has_element?(view, ~s(#parked button[popovertarget="job-40"]))
    end

    test "one job in the bar needs no key to its fills", %{conn: conn, snapshot: snapshot} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, ".pool-key")

      status =
        Fixtures.status(fn document ->
          update_in(document, ["slots", "records"], fn records ->
            Enum.filter(records, &(&1["ticket"] == 41))
          end)
        end)

      publish(%{snapshot | status: status})

      assert has_element?(view, "#slots .pool .cell-held-a")
      refute has_element?(view, ".pool-key")
    end

    test "a job in an unlisted worker's row is not repeated under the slot bar", %{
      conn: conn,
      snapshot: snapshot
    } do
      status =
        Fixtures.status(fn document ->
          Map.update!(document, "runners", fn runners ->
            Enum.reject(runners, &(&1["name"] == "web-app"))
          end)
        end)

      {:ok, view, _html} = live(conn, ~p"/")
      publish(%{snapshot | status: status})

      assert has_element?(view, "#worker-52877")
      refute has_element?(view, "#slots .row")
    end

    test "the queue says nothing of priority while one repository is queued", %{
      conn: conn,
      snapshot: snapshot
    } do
      status =
        Fixtures.status(fn document ->
          update_in(document, ["slots", "records"], fn records ->
            Enum.reject(records, &(&1["label"] == "org/api"))
          end)
        end)

      {:ok, view, _html} = live(conn, ~p"/")
      publish(%{snapshot | status: status})

      assert has_element?(view, "#tile-queue", "1 waiting")
      refute has_element?(view, "#queue-priority")
    end

    test "buttons for one repository's jobs are told apart by job name and ticket", %{
      conn: conn,
      snapshot: snapshot
    } do
      status =
        Fixtures.status(fn document ->
          put_in(document, ["slots", "records", Access.at(3), "label"], "org/api")
        end)

      {:ok, view, _html} = live(conn, ~p"/")
      publish(%{snapshot | status: status})

      assert has_element?(
               view,
               "#queue li:nth-child(1) button",
               "org/api, test, ticket 42, job details"
             )

      assert has_element?(
               view,
               "#queue li:nth-child(2) button",
               "org/api, ticket 43, job details"
             )
    end

    test "every queued and running job opens its own detail view, without an event", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, ~s{#queue li:nth-child(1) button[popovertarget="job-42"]})
      assert has_element?(view, ~s{#queue li:nth-child(2) button[popovertarget="job-43"]})
      assert has_element?(view, ~s(#runner-web-app button[popovertarget="job-41"]))
      assert has_element?(view, ~s(#runner-mobile-app button[popovertarget="job-38"]))
      assert has_element?(view, ~s(#runner-tablet-app button[popovertarget="job-40"]))
      refute has_element?(view, "#idle-runners button")

      for ticket <- [38, 40, 41, 42, 43] do
        assert has_element?(view, "#job-details #job-#{ticket}[popover][role=dialog]")
      end
    end

    test "Cancel on GitHub opens the run only when its URL is known", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               ~s(#job-38 a[href="https://github.example.com/org/mobile-app/actions/runs/8123456789"][target="_blank"][rel="noopener noreferrer"]),
               "Cancel on GitHub"
             )

      refute has_element?(view, "#job-43", "Cancel on GitHub")

      # The run number is text: a second link would go to the same address.
      assert has_element?(view, "#job-38 dd", "8123456789")
      refute has_element?(view, "#job-38 a", "8123456789")
    end

    test "a pull request job's view links its repository, pull request and commit", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#job-38 h2", "org/mobile-app")
      assert has_element?(view, "#job-38", "Android")
      assert has_element?(view, "#job-38", "e2e-android")

      assert has_element?(
               view,
               ~s(#job-38 a[href="https://github.example.com/org/mobile-app/pull/57"]),
               "#57"
             )

      assert has_element?(
               view,
               ~s(#job-38 h2 a[href="https://github.example.com/org/mobile-app"]),
               "org/mobile-app"
             )

      assert has_element?(view, "#job-38", "Keep drafts while offline")
      assert has_element?(view, "#job-38", "feature/offline-drafts")

      assert has_element?(
               view,
               ~s(#job-38 a[href$="/commit/3f9a1c27d84be5a0c6f1e2d93b7a4c58e1d06b72"]),
               "3f9a1c2"
             )

      assert has_element?(view, "#job-38", "dev-alex")
      assert has_element?(view, "#job-38", "Running")
      refute has_element?(view, "#job-38", "Waiting on")
    end

    test "waiting jobs say what they wait for and where they are in the queue", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#job-40", "Waiting for device")
      assert has_element?(view, "#job-40", "the device lock, held by org/mobile-app")
      assert has_element?(view, "#job-40", "none: push run")
      assert has_element?(view, "#job-42", "slot units: 1 of 2 in the queue, needs 2 units")
      assert has_element?(view, "#job-42", "not yet")
      assert has_element?(view, "#job-40", "gave them back for the device")
      assert has_element?(view, "#job-41", "none: workflow_dispatch run")
      assert has_element?(view, "#job-41", "attempt 2")
    end

    test "a job its hooks recorded nothing about shows unknown, not an error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#job-43 h2", "org/api")
      assert has_element?(view, "#job-43 dd", "unknown")
      refute has_element?(view, "#job-43 a[href*=actions]")
      assert has_element?(view, "#job-43", "slot units: 2 of 2 in the queue")
    end

    test "waiting shows GitHub's count beside the host's, and never a 0 it did not get", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#strip-waiting", "GitHub")

      say = &Phoenix.PubSub.broadcast(Dashboard.PubSub, Poller.topic(), {:github_waiting, &1})
      now = System.system_time(:second)

      counted = fn waiting, uncounted, at ->
        {:ok, %{waiting: waiting, uncounted: uncounted, requests: 3}, at}
      end

      for {reading, words} <- [
            {:asking, "asking GitHub…"},
            {counted.(5, [], now - 90), ~r/5 on GitHub, 1m \d\ds ago/},
            {counted.(nil, ["api"], now), "jobs of 1 runner not counted"},
            {counted.(5, ["api", "web-app"], now), "jobs of 2 runners not counted"},
            {:unavailable, "GitHub couldn't be asked"},
            {counted.(5, [], now - 3_600), "GitHub couldn't be asked"}
          ] do
        say.(reading)
        assert has_element?(view, "#strip-waiting .strip-value", "3 waiting here")
        # What the cell says without GitHub stays.
        assert has_element?(view, "#strip-waiting", "2 for slots")
        assert has_element?(view, "#strip-waiting", "1 for the device")
        assert has_element?(view, "#strip-waiting", "longest")
        assert has_element?(view, "#strip-waiting .strip-detail", words)
      end

      refute has_element?(view, "#strip-waiting", "on GitHub")
    end

    test "a page opened between counts shows the last one", %{conn: conn} do
      count = fn -> {:ok, %{waiting: 5, uncounted: [], requests: 3}} end
      start_supervised!({Dashboard.GitHubWaiting.Poller, count: count})
      assert_receive {:github_waiting, {:ok, %{waiting: 5}, _at}}

      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#strip-waiting", "5 on GitHub")
    end

    test "updates when the poller publishes a new picture", %{conn: conn, snapshot: snapshot} do
      {:ok, view, _html} = live(conn, ~p"/")

      status = Fixtures.status(&put_in(&1, ["slots", "records"], []))
      publish(%{snapshot | status: status})

      assert has_element?(view, "#strip-waiting", "0 waiting")
      assert has_element?(view, "#quiet-queue", "Queue: empty")
      refute has_element?(view, "#queue")
    end

    test "says when it last read the host and when the picture last changed", %{
      conn: conn,
      snapshot: snapshot
    } do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#freshness", "updated")
      assert has_element?(view, "#freshness", "last change")

      # A reading with the same picture moves only the read time.
      publish(%{snapshot | fetched_at: 0, changed_at: 0})
      assert view |> element("#freshness") |> render() =~ ~r/updated \d+d \d+h ago/

      Phoenix.PubSub.broadcast(
        Dashboard.PubSub,
        Poller.topic(),
        {:read_at, snapshot.fetched_at + 3_600}
      )

      assert has_element?(view, "#freshness", "updated 0s ago")
      assert view |> element("#freshness") |> render() =~ ~r/last change \d+d \d+h ago/
    end

    test "says so when a waiting job is past the maximum wait", %{conn: conn, snapshot: snapshot} do
      {:ok, view, _html} = live(conn, ~p"/")

      status =
        Fixtures.status(fn document ->
          update_in(document, ["slots", "records", Access.at(3)], &Map.put(&1, "since", 1))
        end)

      publish(%{snapshot | status: status})

      assert has_element?(view, "#queue li:nth-child(1)", "past the maximum wait")
    end
  end

  test "an unused host collapses its empty panels into one quiet group", %{conn: conn} do
    start_poller(stub({:ok, Fixtures.unused_status()}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#verdict.verdict-attention", "No runners configured")
    assert has_element?(view, "#runners", "No runners configured")

    assert has_element?(view, "#quiet-slots", "0 of 6 units in use")
    assert has_element?(view, "#quiet-queue", "Queue: empty")
    assert has_element?(view, "#quiet-events", "none yet")
    refute has_element?(view, "#slots")
    refute has_element?(view, "#queue")
    refute has_element?(view, "#events")
    refute has_element?(view, "#device-lock")
  end

  test "an idle host is all clear, and a high load only would hold", %{conn: conn} do
    status = Fixtures.idle_status(&put_in(&1, ["host", "load_1m"], 9.0))
    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#verdict.verdict-clear",
             "All clear: nothing running, nothing waiting"
           )

    assert has_element?(view, "#quiet-device-lock", "Device lock: free")
    assert has_element?(view, "#gate", "Would hold heavy steps: load 9.00, limit 6")
    refute has_element?(view, "#gate.gate-warn")
    assert has_element?(view, "#meter-load", "1.5× the limit")
  end

  test "a disk the operator chose is named as that, without its path", %{conn: conn} do
    status = Fixtures.status(&put_in(&1, ["host", "disk_configured"], true))
    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#disk-available", "Free on the GRM_DISK_PATH disk")
  end

  test "low space on the Windows drive is named and amber, without a path", %{conn: conn} do
    status =
      Fixtures.idle_status(fn document ->
        document
        |> put_in(["host", "disk_available_mb"], 12_400)
        |> put_in(["host", "disk_windows"], true)
      end)

    start_poller(stub({:ok, status}))
    {:ok, view, html} = live(conn, ~p"/")

    assert has_element?(view, "#verdict.verdict-warning", "Nothing running, disk space low")
    assert has_element?(view, "#disk-available", "Free on the Windows drive")
    assert has_element?(view, "#disk-available", "12 GiB")
    assert has_element?(view, "#disk-available .state-queued", "below the minimum")
    refute html =~ "/mnt"
  end

  test "a host that sends no disk minimum shows free space alone", %{conn: conn} do
    status =
      Fixtures.idle_status(fn document ->
        update_in(document, ["host"], &Map.drop(&1, ["disk_windows", "min_disk_mb"]))
      end)

    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#verdict.verdict-clear")
    assert has_element?(view, "#disk-available", "Free on the runners' disk")
    assert has_element?(view, "#disk-available", "721 GiB")
    refute has_element?(view, "#disk-available", "minimum")
  end

  test "an older host reading shows disk space as unavailable", %{conn: conn} do
    status =
      Fixtures.status(fn document ->
        update_in(
          document,
          ["host"],
          &Map.drop(
            &1,
            ["disk_available_mb", "disk_configured", "disk_windows", "min_disk_mb"]
          )
        )
      end)

    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#disk-available", "Unavailable")
  end

  test "the gate is a warning when it holds heavy steps while jobs run", %{conn: conn} do
    start_poller(stub({:ok, Fixtures.status(&put_in(&1, ["host", "load_1m"], 7.2))}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#gate.gate-warn", "Heavy steps are held: load 7.20, limit 6")
  end

  test "the limits read as the host's defaults, which a step may override", %{conn: conn} do
    start_poller(stub({:ok, Fixtures.status()}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#host", "These are the host's defaults")
  end

  test "running jobs with heavy steps held is a warning, not a wait", %{conn: conn} do
    status =
      Fixtures.status(fn document ->
        document
        |> Map.update!("runners", fn runners ->
          Enum.map(runners, &Map.put(&1, "unit_state", "active"))
        end)
        |> update_in(["slots", "records"], fn records ->
          Enum.filter(records, &(&1["kind"] == "holding"))
        end)
        |> put_in(["host", "load_1m"], 7.2)
      end)

    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#verdict.verdict-warning", "jobs running, heavy steps held")
    # The warning triangle, not the clock.
    assert has_element?(view, ~s(#verdict svg path[d="M8 2.2l6.3 11.1H1.7z"]))
  end

  test "jobs waiting with nothing broken is a waiting verdict", %{conn: conn} do
    status =
      Fixtures.status(
        &update_in(&1, ["runners", Access.at(7)], fn runner ->
          Map.put(runner, "unit_state", "active")
        end)
      )

    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#verdict.verdict-waiting", "3 jobs waiting")
  end

  test "with no runners listed, the empty state says how to point it at a config", %{conn: conn} do
    start_poller(stub({:ok, Fixtures.unused_status()}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#runners", "defaults")
    assert has_element?(view, "#runners", "GRM_CONFIG")
  end

  test "a missing lock file is reported as just that", %{conn: conn} do
    start_poller(stub({:ok, Fixtures.unused_status()}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#quiet-device-lock", "no lock file at GRM_DEVICE_LOCK")
    refute has_element?(view, "#quiet-device-lock", "never")
    refute has_element?(view, "#quiet-device-lock", "Unused")
  end

  test "jobs on runners missing from GRM_RUNNERS are shown, not hidden", %{conn: conn} do
    status =
      Fixtures.status(fn document ->
        document
        |> Map.put("runners", [])
        |> Map.put("workers", [
          %{"pid" => 60_001, "directory" => "/srv/runners/other"},
          %{"pid" => 60_002, "directory" => "/srv/runners/another"}
        ])
      end)

    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#strip-runners", "2 jobs not matched to a runner")

    assert has_element?(
             view,
             "#unlisted-workers",
             "2 jobs that no runner in GRM_RUNNERS matches"
           )

    assert has_element?(view, "#unlisted-workers", "/srv/runners/other")
    assert has_element?(view, "#worker-60002", "pid 60002")
    # No slot record: a worker outside the slot gate runs without waiting.
    assert has_element?(view, "#worker-60001 .state-running", "Running")
    assert has_element?(view, "#worker-60002 .state-running", "Running")
    # With no runners listed the tools may be on defaults; say how to point them at a config.
    assert has_element?(view, "#runners", "GRM_CONFIG")
  end

  test "a stale device lock is called out with the process holding it", %{conn: conn} do
    start_poller(stub({:ok, Fixtures.stale_lock_status()}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#verdict.verdict-attention", "Device lock is stale")
    assert has_element?(view, "#lock-stale", "adb")
    assert has_element?(view, "#lock-stale", "pid 50112")
    assert has_element?(view, "#lock-stale", "report-only")
    refute has_element?(view, "#device-lock", "No leftover process")
  end

  test "under a properly held lock, kill mode says the watchdog can stop leftovers", %{
    conn: conn
  } do
    status = Fixtures.status(&put_in(&1, ["device_lock", "watchdog", "kill"], true))
    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#device-lock .watchdog", "its proper holder")
    assert has_element?(view, "#device-lock .watchdog", "stops it if it is on the allow-list")
    refute has_element?(view, "#device-lock .watchdog", "stops nothing")
  end

  test "a lock held with no live wrapper is flagged before the watchdog calls it stale", %{
    conn: conn
  } do
    status = Fixtures.status(&put_in(&1, ["device_lock", "holder", "alive"], false))
    start_poller(stub({:ok, status}))
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#verdict", "Device lock held with no live wrapper")
    assert has_element?(view, "#lock-orphaned")
  end

  describe "when the status command fails" do
    import ExUnit.CaptureLog

    test "before any reading: says why, and shows no cards", %{conn: conn} do
      capture_log(fn -> start_poller(stub({:error, {:exit_status, 2, "boom"}})) end)
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#no-reading", "No reading yet")
      assert has_element?(view, "#no-reading", "exited with 2")
      assert has_element?(view, "#freshness", "Stale")
      refute has_element?(view, "#overview")
    end

    test "after a reading: keeps it on screen under a stale notice, then recovers", %{conn: conn} do
      snapshot = start_poller(stub({:ok, Fixtures.status()}))
      {:ok, view, _html} = live(conn, ~p"/")

      publish(Snapshot.fail(snapshot, :timeout, snapshot.fetched_at + 5))

      # The verdict itself turns to the stale message.
      assert has_element?(view, "#verdict.verdict-attention", "Stale data")
      # The announced headline stays put while the age counts up in the details.
      assert has_element?(
               view,
               "#verdict .verdict-headline",
               "Stale data: showing the last good reading"
             )

      assert has_element?(view, "#verdict .verdict-details", "It is")
      assert has_element?(view, "#verdict", "did not finish in time")
      refute has_element?(view, "#verdict", "runner down")
      assert has_element?(view, "#freshness", "Stale")
      assert has_element?(view, "#strip-slots", "5 / 6 units")

      publish(snapshot)

      refute has_element?(view, "#verdict", "Stale data")
      assert has_element?(view, "#freshness", "updated")
    end
  end

  describe "relay mode" do
    setup do
      Application.put_env(:dashboard, :relay,
        push_tokens: String.duplicate("t", 32),
        interval_seconds: 5,
        idle_interval_seconds: 300
      )

      on_exit(fn -> Application.delete_env(:dashboard, :relay) end)
      start_supervised!(OpenPages)
      inbox = start_supervised!({Inbox, name: nil})

      {snapshot, poller} = start_relay_poller({Dashboard.Source.Relay, inbox: inbox})

      assert %Snapshot{status: nil, error: :no_push_yet} = snapshot
      %{inbox: inbox, poller: poller}
    end

    # Polls the inbox often, unlike the quiet poller above.
    defp start_relay_poller(source) do
      Dashboard.subscribe()
      poller = start_supervised!({Poller, source: source, interval: 20, max_backoff: 20})
      assert_receive {:snapshot, %Snapshot{} = snapshot}
      {snapshot, poller}
    end

    # The poller broadcasts to this test and to the page from its own process;
    # once it answers, the page's copy is in the page's mailbox ahead of any
    # question the test asks the page next.
    defp broadcast_done(poller), do: :sys.get_state(poller)

    test "waits for the host's first push, then shows it",
         %{conn: conn, inbox: inbox, poller: poller} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#no-reading", "No report yet")
      assert has_element?(view, "#no-reading", "has not pushed its status yet")
      refute has_element?(view, "#no-reading", "Check that")
      assert has_element?(view, "#relay-footer", "this page cannot reach the host")

      :ok = Inbox.offer(inbox, Fixtures.status(), System.system_time(:second), 5)

      assert_receive {:snapshot, %Snapshot{error: nil}}
      broadcast_done(poller)
      refute has_element?(view, "#no-reading")
      assert has_element?(view, "#runner-mobile-app", "Running")
      assert has_element?(view, "#freshness", "updated")
    end

    test "a page counts as open while its socket is connected, and no longer once closed",
         %{conn: conn} do
      # The first render, before a socket, is no open page.
      assert conn |> get(~p"/") |> html_response(200) =~ "No report yet"
      refute OpenPages.any?()

      {:ok, view, _html} = live(conn, ~p"/")
      assert OpenPages.any?()

      page = view.pid
      ref = Process.monitor(page)
      GenServer.stop(page, :normal)
      assert_receive {:DOWN, ^ref, :process, ^page, _reason}
      assert eventually(fn -> not OpenPages.any?() end)
    end

    test "says how often the host pushes, and why a page just opened can be older",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               "#relay-cadence",
               "every 5 seconds while a page like this one is open and every 5 minutes otherwise"
             )

      assert has_element?(view, "#relay-cadence", "up to 5 minutes old")
    end

    test "states the cadence in words, and once when it never changes" do
      cadence = fn assigns ->
        render_component(&DashboardWeb.StatusComponents.push_cadence/1, assigns)
      end

      assert cadence.(interval_seconds: 5, idle_interval_seconds: 5) =~
               "The relay asks the host for a push every 5 seconds."

      refute cadence.(interval_seconds: 5, idle_interval_seconds: 5) =~ "otherwise"

      assert cadence.(interval_seconds: 90, idle_interval_seconds: 120) =~
               "every 90 seconds while"

      assert cadence.(interval_seconds: 90, idle_interval_seconds: 120) =~
               "every 2 minutes otherwise"

      assert cadence.(interval_seconds: 30, idle_interval_seconds: 60) =~
               "every 1 minute otherwise"

      assert cadence.(interval_seconds: 2, idle_interval_seconds: 900) =~ "up to 15 minutes old"
    end

    test "keeps the last push and turns stale when pushes stop",
         %{conn: conn, inbox: inbox, poller: poller} do
      now = System.system_time(:second)
      :ok = Inbox.offer(inbox, Fixtures.status(), now, 5)
      assert_receive {:snapshot, %Snapshot{error: nil}}
      {:ok, view, _html} = live(conn, ~p"/")

      # The same document again, as if it had last arrived an hour ago.
      :ok = Inbox.offer(inbox, Fixtures.status(), now - 3_600, 5)

      assert_receive {:snapshot, %Snapshot{error: {:no_push, _at}}}
      broadcast_done(poller)
      assert has_element?(view, "#verdict", "Stale data: showing the last good reading")
      assert has_element?(view, "#verdict", "Waiting: the runner host has not pushed since")
      refute has_element?(view, "#verdict", "Still retrying")
      assert has_element?(view, "#freshness", "Stale")
      assert has_element?(view, "#runner-mobile-app")
    end
  end

  test "demo mode is labelled", %{conn: conn} do
    start_poller({Dashboard.Source.Demo, []})
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#demo-badge", "Demo data")
    assert has_element?(view, "#runner-mobile-app")
  end

  test "the first render, before the socket connects, already has the reading", %{conn: conn} do
    start_poller(stub({:ok, Fixtures.status()}))

    assert conn |> get(~p"/") |> html_response(200) =~ "org/data-pipeline"
  end
end
