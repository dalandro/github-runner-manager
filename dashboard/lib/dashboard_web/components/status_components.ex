defmodule DashboardWeb.StatusComponents do
  @moduledoc """
  Function components for the status board: freshness header, verdict,
  capacity strip, active mechanism cards and a compact quiet group.

  Every status is stated in words and marked with a shaped icon; colour only
  reinforces it. Components take structs and `now`, call `Dashboard.Overview`
  for anything derived, and hold no logic of their own beyond wording.
  """

  use Phoenix.Component

  alias Dashboard.{Estimate, JobDetails, Overview, Snapshot, Source}
  alias Dashboard.Status
  alias Dashboard.Status.{DeviceLock, Host, SlotRecord, Slots}

  @events_shown 20

  ## Header and notices

  attr :snapshot, Snapshot, required: true
  attr :now, :integer, required: true

  def page_header(assigns) do
    ~H"""
    <header class="page-header">
      <div>
        <h1>Runner host</h1>
        <p class="muted">github-runner-manager</p>
      </div>
      <div class="page-header-status">
        <span :if={@snapshot.demo} class="badge badge-accent" id="demo-badge">
          <.icon name={:info} /> Demo data
        </span>
        <.freshness snapshot={@snapshot} now={@now} />
        <button type="button" class="theme-toggle" id="theme-toggle" phx-update="ignore">
          Theme: auto
        </button>
      </div>
    </header>
    """
  end

  attr :snapshot, Snapshot, required: true
  attr :now, :integer, required: true

  defp freshness(%{snapshot: %Snapshot{error: nil, status: nil}} = assigns) do
    ~H"""
    <span class="badge badge-neutral" id="freshness"><.icon name={:waiting} /> Reading…</span>
    """
  end

  defp freshness(%{snapshot: %Snapshot{error: nil}} = assigns) do
    ~H"""
    <span
      class="badge badge-ok"
      id="freshness"
      title="Updated: last successful read of the host. Last change: runners, slots, queue, lock or events last changed. Load and memory are sampled on every reading."
    >
      <.icon name={:ok} />
      <span class="badge-detail">
        {Overview.freshness_label(@snapshot.fetched_at, @snapshot.changed_at, @now)}
      </span>
    </span>
    """
  end

  defp freshness(assigns) do
    ~H"""
    <span class="badge badge-bad" id="freshness">
      <.icon name={:problem} /> Stale
      <span class="badge-detail">
        {Overview.format_duration(Overview.elapsed(@snapshot.stale_since, @now))}
      </span>
    </span>
    """
  end

  attr :snapshot, Snapshot, required: true
  attr :now, :integer, required: true
  attr :on_github, :any, default: nil, doc: "a `GitHubWaiting.current/2` value"

  def verdict_banner(assigns) do
    verdict =
      if assigns.snapshot.error do
        %{
          level: :attention,
          headline: "Stale data: showing the last good reading",
          details: [
            "It is #{Overview.format_duration(Overview.elapsed(assigns.snapshot.fetched_at, assigns.now))} old",
            failure_detail(assigns.snapshot)
          ]
        }
      else
        Overview.verdict(assigns.snapshot.status, assigns.now, assigns.on_github)
      end

    assigns = assign(assigns, :verdict, verdict)

    ~H"""
    <section id="verdict" class={["verdict", "verdict-#{@verdict.level}"]}>
      <.icon name={verdict_icon(@verdict.level)} />
      <div>
        <%!-- Only the headline is a live region: the details count up every second. --%>
        <div role="status">
          <h2 class="verdict-headline">{@verdict.headline}</h2>
        </div>
        <p :if={@verdict.details != []} class="verdict-details">
          {Enum.join(@verdict.details, " · ")}
        </p>
      </div>
    </section>
    """
  end

  # A relay does not retry anything: it waits for the host's next push.
  defp failure_detail(%Snapshot{relay: true, error: error}),
    do: "Waiting: #{Source.describe_error(error)}."

  defp failure_detail(%Snapshot{error: error}),
    do: "Reading failed: #{Source.describe_error(error)}. Still retrying, less often."

  defp verdict_icon(:clear), do: :ok
  defp verdict_icon(:warning), do: :attention
  defp verdict_icon(:waiting), do: :waiting
  defp verdict_icon(:attention), do: :problem

  attr :interval_seconds, :integer, required: true
  attr :idle_interval_seconds, :integer, required: true

  def push_cadence(%{interval_seconds: same, idle_interval_seconds: same} = assigns) do
    ~H"""
    <p id="relay-cadence">The relay asks the host for a push every {in_words(@interval_seconds)}.</p>
    """
  end

  def push_cadence(assigns) do
    ~H"""
    <p id="relay-cadence">
      The relay asks the host for a push every {in_words(@interval_seconds)} while a page like this one is open
      and every {in_words(@idle_interval_seconds)} otherwise, so a page just opened can be up to {in_words(
        @idle_interval_seconds
      )} old until the next push.
    </p>
    """
  end

  # Push intervals are whole seconds from 2 to 900 (`Dashboard.Relay`).
  defp in_words(seconds) when seconds < 60 or rem(seconds, 60) != 0, do: "#{seconds} seconds"
  defp in_words(60), do: "1 minute"
  defp in_words(seconds), do: "#{div(seconds, 60)} minutes"

  attr :snapshot, Snapshot, required: true

  def no_reading(%{snapshot: %Snapshot{error: nil}} = assigns) do
    ~H"""
    <main class="empty-page" id="no-reading">
      <.icon name={:waiting} />
      <h2>Reading the host…</h2>
      <p class="muted">The first reading has not arrived yet.</p>
    </main>
    """
  end

  def no_reading(%{snapshot: %Snapshot{relay: true}} = assigns) do
    ~H"""
    <main class="empty-page" id="no-reading">
      <.icon name={:waiting} />
      <h2>No report yet</h2>
      <p>Waiting: {Source.describe_error(@snapshot.error)}.</p>
      <p class="muted">
        The host sends its <code>grm-status --json</code>
        document to <code>POST /ingest</code>
        with a push token; this page cannot reach the host.
      </p>
    </main>
    """
  end

  def no_reading(assigns) do
    ~H"""
    <main class="empty-page" id="no-reading">
      <.icon name={:problem} />
      <h2>No reading yet</h2>
      <p>Reading failed: {Source.describe_error(@snapshot.error)}.</p>
      <p class="muted">
        Check that <code>bin/grm-status --json</code>
        works for the user running the dashboard. Retrying in the background.
      </p>
    </main>
    """
  end

  ## Capacity strip and quiet panels

  attr :status, Status, required: true
  attr :now, :integer, required: true
  attr :on_github, :any, default: nil, doc: "a `GitHubWaiting.current/2` value"

  def capacity_strip(assigns) do
    assigns =
      assigns
      |> assign(:counts, Overview.runner_counts(assigns.status))
      |> assign(:unlisted, length(Overview.unlisted_workers(assigns.status)))
      |> assign(:pool, Overview.utilisation(assigns.status.slots))
      |> assign(:queued, length(Overview.queue(assigns.status.slots)))
      |> assign(:parked, length(Overview.parked(assigns.status.slots)))
      |> assign(:longest, Overview.longest_wait(assigns.status.slots, assigns.now))
      |> then(&assign(&1, :waiting, &1.queued + &1.parked))

    ~H"""
    <section id="strip" class="strip" aria-label="Capacity">
      <.strip_cell
        label="Runners"
        id="strip-runners"
        tone={if @counts.down > 0, do: :bad, else: :plain}
      >
        <:value>
          {@counts.running + @counts.queued + @counts.parked} / {length(@status.runners)} busy
        </:value>
        <:detail>
          {@counts.idle} idle<span :if={@counts.down > 0}> · {@counts.down} down</span>
          <span :if={@unlisted > 0}> · {@unlisted} {plural(@unlisted, "job")} not matched to a runner</span>
        </:detail>
      </.strip_cell>
      <.strip_cell
        label="Job slots"
        id="strip-slots"
        tone={if @pool.overcommitted, do: :warn, else: :plain}
      >
        <:value>{@pool.used} / {@pool.capacity} units</:value>
        <:detail>{pool_words(@pool)}</:detail>
      </.strip_cell>
      <.strip_cell
        label="Waiting"
        id="strip-waiting"
        tone={if @waiting > 0 or github_tone?(@on_github), do: :warn, else: :plain}
      >
        <:value>{@waiting} waiting{if @on_github, do: " here"}</:value>
        <:detail :if={@waiting > 0 or @on_github == nil}>
          <span :if={@waiting == 0}>nobody is held back</span>
          <span :if={@queued > 0}>{@queued} for slots</span>
          <span :if={@queued > 0 and @parked > 0}> · </span>
          <span :if={@parked > 0}>{@parked} for the device</span>
          <span :if={@longest != nil}> · longest {Overview.format_duration(@longest)}</span>
        </:detail>
        <:detail :for={words <- github_words(@on_github)}>{words}</:detail>
      </.strip_cell>
    </section>
    """
  end

  # GitHub's count is a line of its own with its age: see `GitHubWaiting`.
  defp github_words(nil), do: []
  defp github_words(:asking), do: ["asking GitHub…"]
  defp github_words(:unavailable), do: ["GitHub couldn't be asked"]

  defp github_words(%{waiting: waiting, uncounted: uncounted, age: age}) do
    count =
      if waiting, do: ["#{waiting} on GitHub, #{Overview.format_duration(age)} ago"], else: []

    count ++ if(uncounted != [], do: [uncounted_words(length(uncounted))], else: [])
  end

  # Short, for a third of a phone's width: the verdict names them and says why.
  defp uncounted_words(count), do: "jobs of #{count} #{plural(count, "runner")} not counted"

  defp github_tone?(%{waiting: waiting, uncounted: uncounted}),
    do: (waiting || 0) > 0 or uncounted != []

  defp github_tone?(reading), do: reading == :unavailable

  attr :label, :string, required: true
  attr :id, :string, required: true
  attr :tone, :atom, values: [:plain, :warn, :bad], default: :plain
  slot :value, required: true
  slot :detail, required: true

  defp strip_cell(assigns) do
    ~H"""
    <div class={["strip-cell", "strip-#{@tone}"]} id={@id}>
      <p class="strip-label"><.icon name={strip_icon(@tone)} /> {@label}</p>
      <p class="strip-value">{render_slot(@value)}</p>
      <p :for={detail <- @detail} class="strip-detail">{render_slot(detail)}</p>
    </div>
    """
  end

  defp strip_icon(:plain), do: :info
  defp strip_icon(:warn), do: :attention
  defp strip_icon(:bad), do: :problem

  attr :status, Status, required: true

  def quiet_group(assigns) do
    assigns =
      assign(
        assigns,
        :panels,
        Enum.filter([:queue, :slots, :device_lock, :events], &Overview.quiet?(assigns.status, &1))
      )

    ~H"""
    <section :if={@panels != []} id="quiet" class="quiet" aria-labelledby="quiet-title">
      <h2 id="quiet-title">Quiet</h2>
      <p :for={panel <- @panels} id={"quiet-#{String.replace(Atom.to_string(panel), "_", "-")}"}>
        <.icon name={:idle} /> {quiet_words(@status, panel)}
      </p>
    </section>
    """
  end

  defp quiet_words(_status, :queue), do: "Queue: empty"
  defp quiet_words(status, :slots), do: "Job slots: 0 of #{status.slots.capacity} units in use"

  defp quiet_words(status, :device_lock) do
    if Overview.lock_condition(status.device_lock) == :absent,
      do: "Device lock: no lock file at GRM_DEVICE_LOCK",
      else: "Device lock: free"
  end

  defp quiet_words(_status, :events), do: "Events: none yet"

  defp pool_words(%{overcommitted: true} = pool),
    do: "overcommitted by #{pool.used - pool.capacity}"

  defp pool_words(%{free: 0}), do: "full"
  defp pool_words(%{free: free}), do: "#{free} free"

  defp lock_word(:held), do: "Held"
  defp lock_word(:orphaned), do: "Unclaimed"
  defp lock_word(:stale), do: "Stale"

  ## Runners

  attr :status, Status, required: true
  attr :now, :integer, required: true

  def runners_card(assigns) do
    groups = Overview.runner_groups(assigns.status)

    assigns =
      assigns
      |> assign(:listed, groups.listed)
      |> assign(:idle, groups.idle)
      |> assign(:unlisted, Overview.unlisted_rows(assigns.status))
      |> assign(:device_repository, device_repository(assigns.status.device_lock))

    ~H"""
    <section class="card" id="runners" aria-labelledby="runners-title">
      <header class="card-header">
        <h2 id="runners-title">Runners</h2>
        <p class="muted">{length(@status.runners)} configured</p>
      </header>
      <p :if={@status.runners == []} class="empty">
        No runners configured in <code>GRM_RUNNERS</code>.
        With no config file, every setting uses defaults. Point <code>GRM_CONFIG</code>
        at one (or copy <code>config.example.env</code>
        to <code>config.env</code>),
        then list runners in <code>GRM_RUNNERS</code>
        and install their units with <code>grm-install-runner</code>.
      </p>
      <ul :if={@listed != []} class="rows">
        <li :for={row <- @listed} class="row" id={"runner-#{row.runner.name}"}>
          <div class="row-main">
            <p class="row-title">
              <.job_link :if={row.record} record={row.record}>{row.runner.name}</.job_link>
              <span :if={!row.record}>{row.runner.name}</span>
            </p>
            <.job_summary :if={row.record} record={row.record} />
            <p :if={names_repository?(row)} class="muted">{row.runner.repository}</p>
          </div>
          <div class="row-side">
            <p class={["state", "state-#{row.activity}"]}>
              <.icon name={activity_icon(row.activity)} /> {activity_word(row.activity)}
            </p>
            <p class="muted">
              {activity_detail(row, @now)}
              <span
                :if={row.activity == :running and row.runner.repository == @device_repository}
                class="chip"
              >
                has the device
              </span>
            </p>
            <.estimate_bar
              :if={row.record}
              estimate={JobDetails.estimate(row.record, @now)}
              id={"runner-#{row.runner.name}-estimate"}
            />
          </div>
        </li>
      </ul>
      <div :if={@unlisted != []} id="unlisted-workers">
        <p>
          {length(@unlisted)} {plural(length(@unlisted), "job")} that no runner in
          <code>GRM_RUNNERS</code>
          matches.
        </p>
        <ul class="rows">
          <li
            :for={%{worker: worker, record: record, activity: activity} <- @unlisted}
            class="row"
            id={"worker-#{worker.pid}"}
          >
            <div class="row-main">
              <p class="row-title">
                <.job_link :if={record} record={record}>
                  {worker.directory}
                </.job_link>
                <span :if={!record}>{worker.directory}</span>
              </p>
              <.job_summary :if={record} record={record} />
            </div>
            <div class="row-side">
              <p class={["state", "state-#{activity}"]}>
                <.icon name={activity_icon(activity)} /> {activity_word(activity)}
              </p>
              <p class="muted">pid {worker.pid}</p>
            </div>
          </li>
        </ul>
      </div>
      <p :if={@idle != []} id="idle-runners" class="idle-runners">
        <.icon name={:idle} />
        <span>{length(@idle)} idle: {Enum.map_join(@idle, ", ", & &1.runner.name)}</span>
      </p>
    </section>
    """
  end

  # The repository, when nothing is known about the row's job or the runner's
  # name does not already give it away.
  defp names_repository?(%{runner: runner, record: record}) do
    is_nil(record) or is_nil(JobDetails.summary(record)) or
      Path.basename(runner.repository) != runner.name
  end

  defp device_repository(%DeviceLock{
         state: :held,
         holder: %{alive: true, repository: repository}
       }),
       do: repository

  defp device_repository(_lock), do: nil

  defp activity_word(:running), do: "Running"
  defp activity_word(:queued), do: "Waiting for slots"
  defp activity_word(:parked), do: "Waiting for device"
  defp activity_word(:down), do: "Down"

  defp activity_icon(:running), do: :active
  defp activity_icon(:queued), do: :waiting
  defp activity_icon(:parked), do: :waiting
  defp activity_icon(:down), do: :problem

  defp activity_detail(%{activity: :down, runner: runner}, _now), do: "unit #{runner.unit_state}"
  defp activity_detail(%{record: nil}, _now), do: "outside the slot gate"

  defp activity_detail(%{activity: :running, record: record}, now),
    do: "#{units(record.units)} · #{since(record, now)}"

  defp activity_detail(%{activity: :queued, record: record}, now),
    do: "needs #{units(record.units)} · #{since(record, now)}"

  defp activity_detail(%{activity: :parked, record: record}, now),
    do: "returned #{units(record.units)} · #{since(record, now)}"

  ## Job slots

  attr :status, Status, required: true
  attr :now, :integer, required: true

  # The bar counts every holder; the lists leave out jobs the runners card shows.
  def slots_card(%{status: %Status{slots: slots} = status} = assigns) do
    holders = slots |> Overview.holders() |> Enum.with_index()
    unshown = holders |> Enum.map(&elem(&1, 0)) |> Overview.without_runner_row(status)

    assigns =
      assigns
      |> assign(:pool, Overview.utilisation(slots))
      |> assign(:holders, holders)
      |> assign(:listed, Enum.filter(holders, fn {record, _index} -> record in unshown end))
      |> assign(:parked, slots |> Overview.parked() |> Overview.without_runner_row(status))

    ~H"""
    <section class="card" id="slots" aria-labelledby="slots-title">
      <header class="card-header">
        <h2 id="slots-title">Job slots</h2>
        <p class="muted">{@pool.used} of {units(@pool.capacity)} in use</p>
      </header>

      <div
        :if={@pool.used > 0}
        class="pool"
        role="img"
        aria-label={"#{@pool.used} of #{@pool.capacity} units in use, #{pool_words(@pool)}"}
      >
        <span :for={cell <- pool_cells(@holders, @pool)} class={["cell", "cell-#{cell}"]}></span>
      </div>

      <p :if={length(@holders) > 1} class="muted pool-key">
        Solid and striped tell neighbouring jobs apart. Dashed is free.
      </p>

      <p :if={@pool.overcommitted} class="notice notice-warn">
        <.icon name={:attention} />
        <span>
          Overcommitted: a job larger than the pool entered alone, or a job was admitted after the
          maximum wait.
        </span>
      </p>

      <p :if={@holders == []} class="empty">No job holds units.</p>
      <h3 :if={@listed != []}>Not in a runner's row</h3>
      <ul :if={@listed != []} class="rows rows-tight">
        <li :for={{record, index} <- @listed} class="row">
          <div class="row-main">
            <p class="row-title">
              <span class={["swatch", "cell-#{holder_style(index)}"]}></span>
              <.job_link record={record}>{record.label}</.job_link>
            </p>
          </div>
          <div class="row-side">
            <p>{units(record.units)}</p>
            <p class="muted">for {since(record, @now)}</p>
          </div>
        </li>
      </ul>

      <div :if={@parked != []} id="parked">
        <h3>Parked</h3>
        <ul class="rows rows-tight">
          <li :for={record <- @parked} class="row">
            <div class="row-main">
              <p class="row-title"><.job_link record={record}>{record.label}</.job_link></p>
              <p class="muted">gave back {units(record.units)} while it waits for the device</p>
            </div>
            <div class="row-side">
              <p class="muted">{since(record, @now)}</p>
            </div>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  # One cell per unit: holders' units first (alternating two styles so adjacent
  # holders stay distinguishable without colour), then free units. Units past
  # capacity are drawn as overcommitted.
  defp pool_cells(holders, pool) do
    held =
      Enum.flat_map(holders, fn {record, index} ->
        List.duplicate(holder_style(index), record.units)
      end)

    {within, beyond} = Enum.split(held, pool.capacity)

    within ++
      List.duplicate("free", pool.capacity - length(within)) ++
      Enum.map(beyond, fn _ -> "over" end)
  end

  defp holder_style(index), do: if(rem(index, 2) == 0, do: "held-a", else: "held-b")

  ## Queue

  attr :slots, Slots, required: true
  attr :now, :integer, required: true

  def queue_card(assigns) do
    assigns = assign(assigns, :queue, Overview.queue(assigns.slots))

    ~H"""
    <section class="card" id="queue" aria-labelledby="queue-title">
      <header class="card-header">
        <h2 id="queue-title">Queue</h2>
        <p class="muted">
          <span id="tile-queue">{length(@queue)} waiting</span>
          · returning jobs first, then by ticket<span
            :if={Overview.priority_can_matter?(@slots)}
            id="queue-priority"
          >. A repository given priority can enter earlier.</span>
        </p>
      </header>
      <ol class="rows rows-tight queue">
        <li :for={{record, index} <- Enum.with_index(@queue, 1)} class="row">
          <span class="position" aria-hidden="true">{index}</span>
          <div class="row-main">
            <p class="row-title"><.job_link record={record}>{record.label}</.job_link></p>
            <.job_summary record={record} />
            <p class="muted">
              needs {units(record.units)} · ticket {record.ticket}
              <span :if={record.kind == :parked} class="chip">back from the device</span>
            </p>
          </div>
          <div class="row-side">
            <p>{since(record, @now)}</p>
            <p :if={Overview.overdue?(record, @slots, @now)} class="state state-queued">
              <.icon name={:attention} /> past the maximum wait
            </p>
          </div>
        </li>
      </ol>
    </section>
    """
  end

  ## Job details

  attr :record, SlotRecord, required: true

  # What a row says about its job; nothing for a job nothing is known about.
  defp job_summary(assigns) do
    assigns = assign(assigns, :summary, JobDetails.summary(assigns.record))

    ~H"""
    <p :if={@summary && @summary.job}>{@summary.job}</p>
    <p :if={@summary && @summary.subject} class="muted job-subject">{@summary.subject}</p>
    """
  end

  attr :record, SlotRecord, required: true
  slot :inner_block, required: true

  # Opens the job's detail view with the browser's own popover: no event
  # reaches the server and no script of ours runs. The row is the target: the
  # button's ::after covers it, so a tap anywhere on the row opens the view.
  # Its accessible name ends in the job and its ticket: one repository can have
  # several jobs, and two pull requests can run the same one.
  defp job_link(assigns) do
    ~H"""
    <button type="button" class="job-link" popovertarget={"job-#{@record.ticket}"}>
      {render_slot(@inner_block)}<span class="visually-hidden">, {JobDetails.job_and_ticket(@record)}, job details</span>
    </button>
    """
  end

  attr :record, SlotRecord, required: true
  attr :status, Status, required: true
  attr :now, :integer, required: true

  @doc """
  One job's detail view, a drawer at the side (a sheet from the bottom on a
  phone) that the job's rows open. Everything comes from the status reading;
  links lead to the job's GitHub server and nothing here acts on the job.
  """
  def job_details(assigns) do
    record = assigns.record

    assigns =
      assigns
      |> assign(:id, "job-#{record.ticket}")
      |> assign(:details, JobDetails.describe(record))
      |> assign(:times, JobDetails.times(record, assigns.now))
      |> assign(:estimate, JobDetails.estimate(record, assigns.now))
      |> assign(:activity, Overview.job_activity(record))
      |> assign(:position, Overview.queue_position(assigns.status.slots, record))
      |> assign(:runner, Overview.runner_for(assigns.status, record))
      |> assign(:device_repository, device_repository(assigns.status.device_lock))

    ~H"""
    <section
      id={@id}
      class="drawer"
      popover
      role="dialog"
      aria-labelledby={"#{@id}-title"}
    >
      <header class="drawer-header">
        <div class="drawer-heading">
          <p class="muted">Job · ticket {@record.ticket}</p>
          <h2 id={"#{@id}-title"}>
            <.maybe_link href={@details.repository_url}>
              {@details.repository || @record.label}
            </.maybe_link>
          </h2>
          <p class={["state", "state-#{@activity}"]}>
            <.icon name={activity_icon(@activity)} /> {activity_word(@activity)}
          </p>
        </div>
        <button
          type="button"
          class="drawer-close"
          autofocus
          popovertarget={@id}
          popovertargetaction="hide"
        >
          Close
        </button>
      </header>

      <dl class="facts drawer-facts">
        <div>
          <dt>Workflow</dt>
          <dd>{known(@details.workflow)}</dd>
        </div>
        <div>
          <dt>Job</dt>
          <dd>{known(@details.job)}</dd>
        </div>
        <div>
          <dt>Run</dt>
          <dd>
            {known(@details.run_id)}
            <span :if={@details.run_attempt && @details.run_attempt > 1} class="muted">
              · attempt {@details.run_attempt}
            </span>
            <%!-- The run's one link: GitHub's page for it, with its cancel button. --%>
            <div :if={@details.run_url}>
              <.maybe_link href={@details.run_url}>Cancel on GitHub</.maybe_link>
            </div>
          </dd>
        </div>
        <div>
          <dt>Pull request</dt>
          <dd>
            <%= case @details.pull_request do %>
              <% :none -> %>
                <span class="muted">none: {@details.event} run</span>
              <% nil -> %>
                {known(nil)}
              <% number -> %>
                <.maybe_link href={@details.pull_request_url}>#{number}</.maybe_link>
                <span :if={@details.pull_request_title} class="drawer-title">
                  {@details.pull_request_title}
                </span>
            <% end %>
          </dd>
        </div>
        <div>
          <dt>Branch</dt>
          <dd>{known(@details.branch)}</dd>
        </div>
        <div>
          <dt>Commit</dt>
          <dd class="mono">
            <.maybe_link href={@details.commit_url}>{known(@details.short_sha)}</.maybe_link>
          </dd>
        </div>
        <div>
          <dt>Event</dt>
          <dd>{known(@details.event)}</dd>
        </div>
        <div>
          <dt>Actor</dt>
          <dd>{known(@details.actor)}</dd>
        </div>
        <div>
          <dt>Runner</dt>
          <dd>{known(if(@runner, do: @runner.name, else: @details.runner))}</dd>
        </div>
        <div :if={@activity != :running}>
          <dt>Waiting on</dt>
          <dd>{waiting_words(@record, @position, @device_repository)}</dd>
        </div>
        <div>
          <dt>Units</dt>
          <dd>{units(@record.units)}</dd>
        </div>
        <div>
          <dt>Queued</dt>
          <dd>{ago(@times.queued_at, @now)}</dd>
        </div>
        <div>
          <dt>Got its units</dt>
          <dd>{units_since(@record, @times.started_at, @now)}</dd>
        </div>
        <div>
          <dt>On the host for</dt>
          <dd>{known(@times.elapsed && Overview.format_duration(@times.elapsed))}</dd>
        </div>
        <div>
          <dt>Expected</dt>
          <dd>
            <%= if @estimate.expected do %>
              about {Estimate.about(@estimate.expected)}
              <span class="muted">· median of the last {@estimate.samples} runs</span>
              <.estimate_bar :if={@estimate.percent} estimate={@estimate} id={"#{@id}-estimate"} />
            <% else %>
              <span class="muted">{Estimate.words(@estimate)}</span>
            <% end %>
          </dd>
        </div>
      </dl>
      <p class="muted drawer-note">
        From the job's own hook record and the slot gate. Links open GitHub; this view changes
        nothing.
      </p>
    </section>
    """
  end

  attr :estimate, :map, required: true
  attr :id, :string, required: true

  # Elapsed against the job's usual duration, the way Rundeck shows a running
  # job against its average: a bar that fills, then the words. Drawn as SVG
  # for the same reason as the host meters.
  defp estimate_bar(assigns) do
    ~H"""
    <div class={["estimate", "estimate-#{@estimate.state}"]} id={@id}>
      <svg :if={@estimate.percent} class="estimate-track" aria-hidden="true" focusable="false">
        <rect class="meter-rail" width="100%" height="100%" rx="3" />
        <rect class="estimate-fill" width={"#{min(@estimate.percent, 100)}%"} height="100%" rx="3" />
      </svg>
      <p class={@estimate.state != :over && "muted"}>
        <.icon :if={@estimate.state == :over} name={:attention} /> {Estimate.words(@estimate)}
      </p>
    </div>
    """
  end

  attr :href, :string, default: nil
  slot :inner_block, required: true

  defp maybe_link(%{href: nil} = assigns) do
    ~H"""
    {render_slot(@inner_block)}
    """
  end

  defp maybe_link(assigns) do
    ~H"""
    <a href={@href} target="_blank" rel="noopener noreferrer">{render_slot(@inner_block)}</a>
    """
  end

  defp known(nil), do: "unknown"
  defp known(value), do: value

  defp ago(nil, _now), do: "unknown"
  defp ago(at, now), do: "#{Overview.format_duration(Overview.elapsed(at, now))} ago"

  # A holder's time is when it last got its units: after the device, that is
  # when it took them back, not when the job started.
  defp units_since(%SlotRecord{kind: :queued}, _at, _now), do: "not yet"
  defp units_since(%SlotRecord{kind: :parked}, _at, _now), do: "gave them back for the device"
  defp units_since(_record, at, now), do: ago(at, now)

  defp waiting_words(%SlotRecord{kind: :parked, unparking: false}, _position, holder),
    do: "the device lock" <> if(holder, do: ", held by #{holder}", else: "")

  defp waiting_words(record, {position, total}, _holder),
    do:
      "slot units: #{position} of #{total} in the queue, needs #{units(record.units)}" <>
        if(record.kind == :parked, do: ", back from the device", else: "")

  defp waiting_words(record, nil, _holder), do: "slot units, needs #{units(record.units)}"

  ## Device lock

  attr :lock, DeviceLock, required: true
  attr :now, :integer, required: true

  def device_lock_card(assigns) do
    assigns = assign(assigns, :condition, Overview.lock_condition(assigns.lock))

    ~H"""
    <section class="card" id="device-lock" aria-labelledby="device-lock-title">
      <header class="card-header">
        <h2 id="device-lock-title">Device lock</h2>
        <p class={["state", "state-lock-#{@condition}"]}>
          <.icon name={lock_icon(@condition)} /> {lock_word(@condition)}
        </p>
      </header>

      <dl :if={@lock.state == :held and @lock.holder} class="facts">
        <div>
          <dt>Repository</dt>
          <dd>{@lock.holder.repository}</dd>
        </div>
        <div>
          <dt>Job</dt>
          <dd>{@lock.holder.job}</dd>
        </div>
        <div>
          <dt>Run</dt>
          <dd class="mono">{@lock.holder.run_id}</dd>
        </div>
        <div>
          <dt>Held for</dt>
          <dd>{Overview.format_duration(Overview.elapsed(@lock.holder.since, @now))}</dd>
        </div>
        <div>
          <dt>Wrapper</dt>
          <dd>
            <span class="mono">pid {@lock.holder.pid}</span>
            <span :if={!@lock.holder.alive}> · no longer running</span>
          </dd>
        </div>
      </dl>

      <p :if={@condition == :orphaned} class="notice notice-warn" id="lock-orphaned">
        <.icon name={:attention} />
        <span>
          The lock is held but no live wrapper claims it: a process probably inherited it. The
          watchdog reports such a holder once it is {Overview.format_duration(
            @lock.watchdog_min_age_seconds
          )} old.
        </span>
      </p>

      <div :if={@condition == :stale} class="notice notice-bad" id="lock-stale">
        <.icon name={:problem} />
        <div>
          <p><strong>Stale: the lock is held by a process that is not the wrapper.</strong></p>
          <ul class="plain">
            <li :for={holder <- @lock.stale}>
              <span class="mono">{holder.command}</span>
              · <span class="mono">pid {holder.pid}</span>
              · fd {holder.fd} · process age {Overview.format_duration(holder.age_seconds)}
            </li>
          </ul>
          <p :if={!@lock.watchdog_kill}>
            The watchdog is report-only; nothing will be stopped automatically.
          </p>
          <p :if={@lock.watchdog_kill}>
            Kill mode is on: the watchdog sends TERM to allow-listed commands on its next run.
          </p>
        </div>
      </div>

      <p :if={@condition == :held} class="muted watchdog">
        No leftover process is holding the device: the job above is its proper holder. {if @lock.watchdog_kill,
          do:
            "If one is left behind, the watchdog reports it, and stops it if it is on the allow-list.",
          else: "If one is left behind, the watchdog only reports it and stops nothing."}
      </p>
    </section>
    """
  end

  defp lock_icon(:held), do: :active
  defp lock_icon(:orphaned), do: :attention
  defp lock_icon(:stale), do: :problem

  ## Host

  attr :host, Host, required: true
  attr :busy, :boolean, required: true

  def host_card(assigns) do
    assigns =
      assigns
      |> assign(:gate, Overview.gate_summary(assigns.host, assigns.busy))
      |> assign(:readings, Overview.load_gate(assigns.host))
      |> assign(:disk, Overview.disk_level(assigns.host))
      |> assign(:multiple, Overview.times_limit(assigns.host.load_1m, assigns.host.max_load))

    ~H"""
    <section class="card" id="host" aria-labelledby="host-title">
      <header class="card-header">
        <h2 id="host-title">Host</h2>
      </header>
      <p id="gate" class={["gate", "gate-#{@gate.tone}"]}>
        <.icon name={gate_icon(@gate.state)} /> {@gate.sentence}
      </p>

      <div class="meters">
        <.meter
          id="meter-load"
          label="Load, 1 min"
          value={Overview.format_number(@host.load_1m)}
          limit={
            Enum.join(
              Enum.reject(["limit #{Overview.format_number(@host.max_load)}", @multiple], &is_nil/1),
              " · "
            )
          }
          mark="limit"
          percent={Overview.meter_percent(@host.load_1m, @host.max_load && @host.max_load * 2)}
          verdict={load_verdict(@readings.load)}
          problem={@gate.tone == :warn and @readings.load != :ok}
        />
        <.meter
          id="meter-memory"
          label="Memory available"
          value={"#{Overview.format_memory(@host.memory_available_mb)} GB"}
          limit={"minimum #{Overview.format_memory(@host.min_memory_mb)} GB"}
          percent={
            Overview.meter_percent(
              @host.memory_available_mb,
              @host.min_memory_mb && @host.min_memory_mb * 2
            )
          }
          verdict={memory_verdict(@readings.memory)}
          problem={@gate.tone == :warn and @readings.memory != :ok}
        />
        <.meter
          :if={@host.min_disk_mb}
          id="disk-available"
          label={"Free on the #{Overview.disk_name(@host)}"}
          value={Overview.format_disk(@host.disk_available_mb)}
          limit={"minimum #{Overview.format_disk(@host.min_disk_mb)}"}
          percent={Overview.meter_percent(@host.disk_available_mb, @host.min_disk_mb * 2)}
          verdict={disk_verdict(@disk)}
          problem={@disk == :low}
        />
        <div :if={!@host.min_disk_mb} id="disk-available">
          <p class="meter-label">Free on the {Overview.disk_name(@host)}</p>
          <p class="meter-value">{Overview.format_disk(@host.disk_available_mb)}</p>
        </div>
      </div>
      <p class="muted">
        <code>wait-for-load</code>
        lets a heavy step start when load is below the limit and memory is at or above the minimum{if @host.cpus,
          do: "; #{@host.cpus} CPUs",
          else: ""}. These are the host's defaults; a step may pass its own with
        <code>--max-load</code>
        or <code>--min-mem-mb</code>.
      </p>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :limit, :string, required: true
  attr :mark, :string, default: "minimum"
  attr :percent, :integer, required: true
  attr :verdict, :string, required: true
  attr :problem, :boolean, required: true

  # The threshold sits at mid-scale, so the marker never moves and the bar
  # reads the same way for every meter: how far from the line. Drawn as SVG
  # because widths are attributes there; the content security policy forbids
  # inline styles.
  defp meter(assigns) do
    ~H"""
    <div class="meter" id={@id}>
      <p class="meter-label">{@label}</p>
      <p class="meter-value">{@value}</p>
      <svg class={["meter-track", @problem && "meter-problem"]} aria-hidden="true" focusable="false">
        <rect class="meter-rail" width="100%" height="100%" rx="5" />
        <rect class="meter-fill" width={"#{@percent}%"} height="100%" rx="5" />
        <rect class="meter-mark" x="50%" width="2" height="100%" />
      </svg>
      <p class="meter-caption" aria-hidden="true">{@mark}</p>
      <p class="muted">
        {@limit} ·
        <span class={@problem && "state state-queued"}>
          <.icon :if={@problem} name={:attention} /> {@verdict}
        </span>
      </p>
    </div>
    """
  end

  defp gate_icon(:open), do: :ok
  defp gate_icon(:holding), do: :attention
  defp gate_icon(:would_hold), do: :idle

  defp load_verdict(:ok), do: "below the limit"
  defp load_verdict(:over), do: "at or over the limit"
  defp load_verdict(:unknown), do: "reading unavailable"

  defp memory_verdict(:ok), do: "enough"
  defp memory_verdict(:under), do: "below the minimum"
  defp memory_verdict(:unknown), do: "reading unavailable"

  defp disk_verdict(:ok), do: "enough"
  defp disk_verdict(:low), do: "below the minimum"
  defp disk_verdict(:unknown), do: "reading unavailable"

  ## Events

  attr :events, :list, required: true
  attr :now, :integer, required: true

  def events_card(assigns) do
    assigns =
      assign(assigns, :recent, assigns.events |> Enum.reverse() |> Enum.take(@events_shown))

    ~H"""
    <section class="card" id="events" aria-labelledby="events-title">
      <header class="card-header">
        <h2 id="events-title">Recent events</h2>
        <p class="muted">newest first</p>
      </header>
      <ul class="events">
        <li :for={event <- @recent}>
          <span class="event-time">
            {Overview.format_duration(Overview.elapsed(event.at, @now))} ago
          </span>
          <span class={["event-kind", "event-#{event_tone(event.kind)}"]}>{event.kind}</span>
          <span class="event-text">
            <strong>{event.subject}</strong> <span class="muted">{event.detail}</span>
          </span>
        </li>
      </ul>
    </section>
    """
  end

  defp event_tone(kind) when kind in ~w(reap stale kill overcommit lock-timeout), do: "bad"
  defp event_tone(kind) when kind in ~w(queue park unpark lock-wait), do: "warn"
  defp event_tone(_kind), do: "plain"

  ## Small pieces

  attr :name, :atom,
    required: true,
    values: [:ok, :active, :idle, :waiting, :attention, :problem, :info]

  @doc """
  A 16-pixel status mark. Each meaning has its own outline, so states remain
  distinguishable in greyscale: tick, filled dot, hollow ring, clock, triangle,
  cross, and the letter i.
  """
  def icon(assigns) do
    ~H"""
    <svg class="icon" viewBox="0 0 16 16" aria-hidden="true" focusable="false">
      <%= case @name do %>
        <% :ok -> %>
          <circle cx="8" cy="8" r="6.25" fill="none" stroke="currentColor" stroke-width="1.5" />
          <path
            d="M5.2 8.3l1.9 1.9 3.7-4.1"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-linejoin="round"
          />
        <% :active -> %>
          <circle cx="8" cy="8" r="5" fill="currentColor" />
        <% :idle -> %>
          <circle cx="8" cy="8" r="5" fill="none" stroke="currentColor" stroke-width="1.5" />
        <% :waiting -> %>
          <circle cx="8" cy="8" r="6.25" fill="none" stroke="currentColor" stroke-width="1.5" />
          <path
            d="M8 4.6V8l2.3 1.5"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-linejoin="round"
          />
        <% :attention -> %>
          <path
            d="M8 2.2l6.3 11.1H1.7z"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
            stroke-linejoin="round"
          />
          <path d="M8 6.6v3.1" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
          <circle cx="8" cy="11.6" r=".85" fill="currentColor" />
        <% :problem -> %>
          <circle cx="8" cy="8" r="6.25" fill="none" stroke="currentColor" stroke-width="1.5" />
          <path
            d="M5.7 5.7l4.6 4.6M10.3 5.7l-4.6 4.6"
            stroke="currentColor"
            stroke-width="1.5"
            stroke-linecap="round"
          />
        <% :info -> %>
          <circle cx="8" cy="8" r="6.25" fill="none" stroke="currentColor" stroke-width="1.5" />
          <path d="M8 7.4v3.6" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
          <circle cx="8" cy="5.1" r=".85" fill="currentColor" />
      <% end %>
    </svg>
    """
  end

  defp since(record, now), do: Overview.format_duration(Overview.elapsed(record.since, now))

  defp units(count), do: "#{count} #{plural(count, "unit")}"

  defp plural(1, word), do: word
  defp plural(_count, word), do: word <> "s"
end
