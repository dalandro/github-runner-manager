defmodule Dashboard.Overview do
  @moduledoc """
  Pure functions that turn a `Dashboard.Status` into what the page states:
  who is doing what, how full the pool is, who waits and for how long, whether
  the device lock is healthy, and whether the load gate is open.

  Nothing here reads a clock or a process; `now` is always an argument (epoch
  seconds), so every derived value can be tested with plain data.
  """

  alias Dashboard.{GitHubWaiting, JobDetails, Status}
  alias Dashboard.Status.{DeviceLock, Host, Runner, SlotRecord, Slots, Worker}

  @type activity :: :running | :queued | :parked | :idle | :down
  @type runner_row :: %{runner: Runner.t(), activity: activity(), record: SlotRecord.t() | nil}

  # The order the page lists runners in; idle ones are set apart.
  @listed_activities [:running, :queued, :parked, :down]

  @doc """
  What each runner is doing, in configuration order.

  A runner's job is matched to its slot record through the worker pid, which is
  the holder the job hooks register.

    * `:down` - the systemd unit is not active
    * `:idle` - the unit is up and no job worker is running
    * `:queued` - a job is waiting for slot units
    * `:parked` - a job gave its units back while it waits for the device
    * `:running` - a job is running (holding units, or outside the slot gate)
  """
  @spec runners(Status.t()) :: [runner_row()]
  def runners(%Status{runners: runners, slots: slots}) do
    by_holder = records_by_holder(slots)

    Enum.map(runners, fn runner ->
      record = runner.worker_pid && Map.get(by_holder, runner.worker_pid)
      %{runner: runner, activity: activity(runner, record), record: record}
    end)
  end

  # One record per process. A process can hold two tickets (it parked, then
  # acquired again): its row shows the newer one.
  defp records_by_holder(%Slots{} = slots), do: slots |> jobs() |> Map.new(&{&1.holder_pid, &1})

  defp activity(%Runner{unit_state: state}, _record) when state != "active", do: :down
  defp activity(%Runner{worker_pid: nil}, _record), do: :idle
  defp activity(_runner, %SlotRecord{} = record), do: job_activity(record)
  defp activity(_runner, nil), do: :running

  @doc "Counts runners per activity, for the summary line."
  @spec runner_counts(Status.t()) :: %{activity() => non_neg_integer()}
  def runner_counts(%Status{} = status) do
    counts = status |> runners() |> Enum.frequencies_by(& &1.activity)
    Map.merge(%{running: 0, queued: 0, parked: 0, idle: 0, down: 0}, counts)
  end

  @doc """
  The runners as the page lists them: running jobs first, then jobs waiting for
  slots, jobs waiting for the device and down runners. Idle runners are set
  apart. Configuration order holds within each group.
  """
  @spec runner_groups(Status.t()) :: %{listed: [runner_row()], idle: [runner_row()]}
  def runner_groups(%Status{} = status) do
    groups = status |> runners() |> Enum.group_by(& &1.activity)

    %{
      listed: Enum.flat_map(@listed_activities, &Map.get(groups, &1, [])),
      idle: Map.get(groups, :idle, [])
    }
  end

  @doc "Busy workers no configured runner claims, in document order."
  @spec unlisted_workers(Status.t()) :: [Worker.t()]
  def unlisted_workers(%Status{runners: runners, workers: workers}) do
    listed = MapSet.new(runners, & &1.worker_pid)
    Enum.reject(workers, &MapSet.member?(listed, &1.pid))
  end

  @doc """
  The unlisted workers with their slot records and what they are doing, as the
  page lists them. One without a record is outside the slot gate: it runs.
  """
  @spec unlisted_rows(Status.t()) :: [
          %{
            worker: Worker.t(),
            record: SlotRecord.t() | nil,
            activity: :running | :queued | :parked
          }
        ]
  def unlisted_rows(%Status{slots: slots} = status) do
    by_holder = records_by_holder(slots)

    for worker <- unlisted_workers(status) do
      record = Map.get(by_holder, worker.pid)
      activity = if record, do: job_activity(record), else: :running
      %{worker: worker, record: record, activity: activity}
    end
  end

  @doc "Whether any runner, unlisted worker or slot record represents work."
  @spec busy?(Status.t()) :: boolean()
  def busy?(%Status{} = status) do
    Enum.any?(runners(status), &(&1.activity in [:running, :queued, :parked])) or
      unlisted_workers(status) != [] or status.slots.records != []
  end

  @doc """
  The host verdict, with problems before waiting work and running work.
  `on_github` is what GitHub said about the jobs it is holding for this host's
  runners. Its count stands beside the host's own, never added to it: a job a
  runner took since GitHub was asked is in both.
  """
  @spec verdict(Status.t(), non_neg_integer(), GitHubWaiting.current()) :: %{
          level: :clear | :warning | :waiting | :attention,
          headline: String.t(),
          details: [String.t()]
        }
  def verdict(%Status{} = status, now, on_github \\ nil) do
    down = status |> runners() |> Enum.filter(&(&1.activity == :down))
    unlisted = length(unlisted_workers(status))
    queued = length(queue(status.slots))
    parked = length(parked(status.slots))
    {held_by_github, uncounted} = from_github(on_github)
    running = running_jobs(status)
    pool = utilisation(status.slots)
    lock = lock_condition(status.device_lock)
    gate = gate_summary(status.host, busy?(status))
    low_disk? = disk_level(status.host) == :low

    jobs = jobs(status.slots)
    slow = Enum.filter(jobs, &JobDetails.slowest?(&1, now))

    warnings =
      [
        if(gate.state == :holding, do: "heavy steps held"),
        if(slow != [], do: "#{counted(length(slow), "job")} slower than any recent run"),
        if(low_disk?, do: "disk space low")
      ]
      |> Enum.reject(&is_nil/1)

    problems =
      [
        if(down != [],
          do:
            "#{counted(length(down), "runner")} down: " <>
              Enum.map_join(down, ", ", & &1.runner.name)
        ),
        if(status.runners == [], do: "No runners configured"),
        if(unlisted > 0 and status.runners != [],
          do:
            "#{counted(unlisted, "job")} on #{if unlisted == 1, do: "a runner", else: "runners"} not in GRM_RUNNERS"
        ),
        if(lock == :stale, do: "Device lock is stale"),
        if(lock == :orphaned, do: "Device lock held with no live wrapper")
      ]
      |> Enum.reject(&is_nil/1)

    details =
      [
        if(queued > 0,
          do:
            "#{counted(queued, "job")} waiting for slot units, longest #{format_duration(longest_wait(status.slots, now))}"
        ),
        if(parked > 0,
          do:
            "#{counted(parked, "job")} waiting for the device" <>
              lock_holder_detail(status.device_lock)
        ),
        if(held_by_github > 0,
          do:
            "#{counted(held_by_github, "job")} on GitHub waiting for a runner, " <>
              "counted #{format_duration(on_github.age)} ago"
        ),
        if(uncounted != [], do: uncounted_words(uncounted)),
        if(on_github == :unavailable,
          do: "GitHub couldn't be asked, so jobs it is holding are not counted"
        ),
        if(running > 0,
          do: "#{counted(running, "job")} running, #{pool.free} of #{pool.capacity} units free"
        ),
        if(gate.state == :holding, do: gate.sentence),
        if(low_disk?, do: low_disk_sentence(status.host)),
        if(slow != [],
          do: "Slower than any recent run: " <> Enum.map_join(slow, ", ", &name_among(&1, jobs))
        )
      ]
      |> Enum.reject(&is_nil/1)

    # Without GitHub's answer, only this host is known to be clear.
    clear =
      if on_github in [:asking, :unavailable] or uncounted != [],
        do: "All clear here",
        else: "All clear"

    waiting =
      [
        if(queued + parked > 0, do: "#{counted(queued + parked, "job")} waiting here"),
        if(held_by_github > 0, do: "#{counted(held_by_github, "job")} waiting on GitHub")
      ]
      |> Enum.reject(&is_nil/1)

    {level, headline} =
      cond do
        problems != [] ->
          {:attention, Enum.join(problems, " · ")}

        waiting != [] ->
          {:waiting, waiting_headline(waiting, on_github)}

        warnings != [] ->
          {:warning, Enum.join([running_words(running) | warnings], ", ")}

        running > 0 ->
          {:clear, "#{clear}: #{counted(running, "job")} running"}

        true ->
          {:clear, "#{clear}: nothing running, nothing waiting"}
      end

    %{level: level, headline: headline, details: details}
  end

  # "here" only means something once GitHub's jobs are on the page too.
  defp waiting_headline([here], nil), do: String.replace_suffix(here, " here", "")
  defp waiting_headline(parts, _on_github), do: Enum.join(parts, " · ")

  defp from_github(%{waiting: waiting, uncounted: uncounted}), do: {waiting || 0, uncounted}
  defp from_github(_off_or_unknown), do: {0, []}

  defp uncounted_words(names),
    do: "GitHub jobs for #{Enum.join(names, ", ")} can't be counted: no labels in GRM_RUNNERS"

  # Jobs running, counted once per process: listed runners running a job,
  # workers no runner claims, and slot holders, less anyone queued or parked.
  defp running_jobs(%Status{slots: %Slots{records: records}} = status) do
    waiting = for %SlotRecord{kind: kind, holder_pid: pid} <- records, kind != :holding, do: pid

    running =
      for(%{activity: :running, runner: runner} <- runners(status), do: runner.worker_pid) ++
        Enum.map(unlisted_workers(status), & &1.pid) ++
        for(%SlotRecord{kind: :holding, holder_pid: pid} <- records, do: pid)

    running |> MapSet.new() |> MapSet.difference(MapSet.new(waiting)) |> MapSet.size()
  end

  defp running_words(0), do: "Nothing running"
  defp running_words(running), do: "#{counted(running, "job")} running"

  defp low_disk_sentence(host) do
    "Disk space low: #{format_disk(host.disk_available_mb)} free on the #{disk_name(host)}, " <>
      "minimum #{format_disk(host.min_disk_mb)}"
  end

  defp counted(1, word), do: "1 #{word}"
  defp counted(count, word), do: "#{count} #{word}s"

  # The repository, and which of its jobs when it has more than one.
  defp name_among(job, jobs) do
    if Enum.count(jobs, &(&1.label == job.label)) > 1,
      do: "#{job.label} (#{JobDetails.job_and_ticket(job)})",
      else: job.label
  end

  defp lock_holder_detail(%DeviceLock{state: :held, holder: %{alive: true} = holder}),
    do: ", held by #{holder.repository}"

  defp lock_holder_detail(_lock), do: ""

  @doc "Whether a panel has nothing requiring a full card."
  @spec quiet?(Status.t(), :queue | :slots | :device_lock | :events) :: boolean()
  def quiet?(%Status{slots: slots}, :queue), do: queue(slots) == []

  def quiet?(%Status{slots: slots}, :slots),
    do: holders(slots) == [] and parked(slots) == [] and slots.used == 0

  def quiet?(%Status{device_lock: lock}, :device_lock),
    do: lock_condition(lock) in [:free, :absent]

  def quiet?(%Status{events: events}, :events), do: events == []

  @doc """
  How full the pool is. `used` can exceed `capacity`: the gate admits an
  oversized job alone and admits anyone after the maximum wait.
  """
  @spec utilisation(Slots.t()) :: %{
          used: non_neg_integer(),
          capacity: pos_integer(),
          free: non_neg_integer(),
          percent: non_neg_integer(),
          overcommitted: boolean()
        }
  def utilisation(%Slots{used: used, capacity: capacity}) do
    %{
      used: used,
      capacity: capacity,
      free: max(capacity - used, 0),
      percent: if(capacity > 0, do: round(used * 100 / capacity), else: 0),
      overcommitted: used > capacity
    }
  end

  @doc "Records holding units, longest-held first; records without a time come last."
  @spec holders(Slots.t()) :: [SlotRecord.t()]
  def holders(%Slots{records: records}) do
    records
    |> Enum.filter(&(&1.kind == :holding))
    |> Enum.sort_by(&{is_nil(&1.since), &1.since, &1.ticket})
  end

  @doc """
  Who is waiting for units: jobs asking for their parked units back first, then
  the queue, each by ticket. The gate lets repositories in `slots/first` in
  earlier; `grm-status` does not publish that list.
  """
  @spec queue(Slots.t()) :: [SlotRecord.t()]
  def queue(%Slots{records: records}) do
    records
    |> Enum.filter(&(&1.kind == :queued or (&1.kind == :parked and &1.unparking)))
    |> Enum.sort_by(&{&1.kind == :queued, &1.ticket})
  end

  @doc """
  Whether a priority list (`slots/first`) could change the order of `queue/1`:
  only when jobs of more than one repository are queued. Jobs asking for their
  parked units back go first whatever the list says.
  """
  @spec priority_can_matter?(Slots.t()) :: boolean()
  def priority_can_matter?(%Slots{records: records}) do
    queued = for %{kind: :queued, label: label} <- records, uniq: true, do: label
    length(queued) > 1
  end

  @doc "Jobs that returned their units and are waiting for the device, not for units."
  @spec parked(Slots.t()) :: [SlotRecord.t()]
  def parked(%Slots{records: records}) do
    records
    |> Enum.filter(&(&1.kind == :parked and not &1.unparking))
    |> Enum.sort_by(& &1.ticket)
  end

  @doc "Every job the slot gate knows, in ticket order: the jobs with a detail view."
  @spec jobs(Slots.t()) :: [SlotRecord.t()]
  def jobs(%Slots{records: records}), do: Enum.sort_by(records, & &1.ticket)

  @doc "A waiting job's place in `queue/1` and the queue's length, or `nil`."
  @spec queue_position(Slots.t(), SlotRecord.t()) :: {pos_integer(), pos_integer()} | nil
  def queue_position(%Slots{} = slots, %SlotRecord{ticket: ticket}) do
    queue = queue(slots)

    case Enum.find_index(queue, &(&1.ticket == ticket)) do
      nil -> nil
      index -> {index + 1, length(queue)}
    end
  end

  @doc """
  What a job is doing, in the words of `runners/1`, which uses it for busy
  runners: a job asking for its parked units back waits for slots again.
  """
  @spec job_activity(SlotRecord.t()) :: :running | :queued | :parked
  def job_activity(%SlotRecord{kind: :holding}), do: :running
  def job_activity(%SlotRecord{kind: :queued}), do: :queued
  def job_activity(%SlotRecord{kind: :parked, unparking: true}), do: :queued
  def job_activity(%SlotRecord{kind: :parked}), do: :parked

  @doc "The configured runner whose busy worker is the job's holder, or `nil`."
  @spec runner_for(Status.t(), SlotRecord.t()) :: Runner.t() | nil
  def runner_for(%Status{runners: runners}, %SlotRecord{holder_pid: pid}),
    do: Enum.find(runners, &(&1.worker_pid == pid))

  @doc """
  The records among `records` that no row in the runners card shows. Compared by
  ticket, not by process: a process with two tickets has a row for one of them.
  """
  @spec without_runner_row([SlotRecord.t()], Status.t()) :: [SlotRecord.t()]
  def without_runner_row(records, %Status{} = status) do
    shown =
      for %{record: %SlotRecord{ticket: ticket}} <- runners(status) ++ unlisted_rows(status),
          into: MapSet.new(),
          do: ticket

    Enum.reject(records, &MapSet.member?(shown, &1.ticket))
  end

  @doc "Seconds since an epoch time, never negative; `nil` when the time is unknown."
  @spec elapsed(non_neg_integer() | nil, non_neg_integer()) :: non_neg_integer() | nil
  def elapsed(nil, _now), do: nil
  def elapsed(since, now), do: max(now - since, 0)

  @doc "The longest current wait in the queue, in seconds, or `nil` when nobody waits."
  @spec longest_wait(Slots.t(), non_neg_integer()) :: non_neg_integer() | nil
  def longest_wait(%Slots{} = slots, now) do
    slots
    |> queue()
    |> Enum.map(&elapsed(&1.since, now))
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> nil end)
  end

  @doc """
  Whether a waiting job has passed the gate's maximum wait, after which the
  gate admits it regardless of capacity.
  """
  @spec overdue?(SlotRecord.t(), Slots.t(), non_neg_integer()) :: boolean()
  def overdue?(%SlotRecord{since: since}, %Slots{max_wait_seconds: max_wait}, now)
      when is_integer(since) and is_integer(max_wait),
      do: now - since >= max_wait

  def overdue?(_record, _slots, _now), do: false

  @doc """
  The device lock in one word.

    * `:absent` - no file at the configured lock path
    * `:free` - nobody holds it
    * `:held` - held by a live wrapper, nothing suspicious
    * `:orphaned` - held, but no live wrapper claims it; the watchdog will call
      it stale once the holding process is old enough
    * `:stale` - the watchdog reports at least one stale holder
  """
  @spec lock_condition(DeviceLock.t()) :: :absent | :free | :held | :orphaned | :stale
  def lock_condition(%DeviceLock{stale: [_ | _]}), do: :stale
  def lock_condition(%DeviceLock{state: :held, holder: %{alive: true}}), do: :held
  def lock_condition(%DeviceLock{state: :held}), do: :orphaned
  def lock_condition(%DeviceLock{state: state}), do: state

  @doc """
  The load gate as `wait-for-load` evaluates it: open when load is strictly
  below the limit and available memory is at or above the minimum. A missing
  reading is `:unknown`, and an unknown reading does not open the gate.
  """
  @spec load_gate(Host.t()) :: %{
          load: :ok | :over | :unknown,
          memory: :ok | :under | :unknown,
          open: boolean()
        }
  def load_gate(%Host{} = host) do
    load = compare_load(host.load_1m, host.max_load)
    memory = compare_memory(host.memory_available_mb, host.min_memory_mb)
    %{load: load, memory: memory, open: load == :ok and memory == :ok}
  end

  @doc "The gate sentence, warning only while work runs or waits."
  @spec gate_summary(Host.t(), boolean()) :: %{
          state: :open | :holding | :would_hold,
          tone: :plain | :warn,
          sentence: String.t()
        }
  def gate_summary(%Host{} = host, busy?) do
    gate = load_gate(host)

    reasons =
      [
        case gate.load do
          :ok -> nil
          :over -> "load #{format_number(host.load_1m)}, limit #{format_number(host.max_load)}"
          :unknown -> "load reading unavailable"
        end,
        case gate.memory do
          :ok ->
            nil

          :under ->
            "#{format_memory(host.memory_available_mb)} GB free, minimum #{format_memory(host.min_memory_mb)} GB"

          :unknown ->
            "memory reading unavailable"
        end
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("; ")

    cond do
      gate.open -> %{state: :open, tone: :plain, sentence: "Heavy steps may start"}
      busy? -> %{state: :holding, tone: :warn, sentence: "Heavy steps are held: " <> reasons}
      true -> %{state: :would_hold, tone: :plain, sentence: "Would hold heavy steps: " <> reasons}
    end
  end

  @doc "A reading at or above its positive limit, as a multiple with one decimal."
  @spec times_limit(number() | nil, number() | nil) :: String.t() | nil
  def times_limit(value, limit)
      when is_number(value) and is_number(limit) and limit > 0 and value >= limit,
      do: :erlang.float_to_binary(value / limit, decimals: 1) <> "× the limit"

  def times_limit(_value, _limit), do: nil

  defp compare_load(nil, _maximum), do: :unknown
  defp compare_load(_load, nil), do: :unknown
  defp compare_load(load, maximum) when load < maximum, do: :ok
  defp compare_load(_load, _maximum), do: :over

  defp compare_memory(nil, _minimum), do: :unknown
  defp compare_memory(_available, nil), do: :unknown
  defp compare_memory(available, minimum) when available >= minimum, do: :ok
  defp compare_memory(_available, _minimum), do: :under

  @doc """
  Position of a reading on a meter, as a whole percentage clamped to 0..100.
  The scale is the caller's choice; the page uses twice the threshold for load
  so the limit sits mid-scale.
  """
  @spec meter_percent(number() | nil, number() | nil) :: non_neg_integer()
  def meter_percent(nil, _scale), do: 0
  def meter_percent(_value, nil), do: 0
  def meter_percent(_value, scale) when scale <= 0, do: 0
  def meter_percent(value, scale), do: (value * 100 / scale) |> round() |> max(0) |> min(100)

  @doc """
  A duration in the two most significant units: `"42s"`, `"3m 05s"`,
  `"2h 07m"`, `"3d 04h"`. Unknown durations render as an em dash.
  """
  @spec format_duration(non_neg_integer() | nil) :: String.t()
  def format_duration(nil), do: "—"
  def format_duration(seconds) when seconds < 60, do: "#{seconds}s"

  def format_duration(seconds) when seconds < 3600,
    do: "#{div(seconds, 60)}m #{pad(rem(seconds, 60))}s"

  def format_duration(seconds) when seconds < 86_400,
    do: "#{div(seconds, 3600)}h #{pad(div(rem(seconds, 3600), 60))}m"

  def format_duration(seconds),
    do: "#{div(seconds, 86_400)}d #{pad(div(rem(seconds, 86_400), 3600))}h"

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc "The ages of the last successful host read and the last state change."
  @spec freshness_label(non_neg_integer() | nil, non_neg_integer() | nil, non_neg_integer()) ::
          String.t()
  def freshness_label(fetched_at, changed_at, now) do
    updated = "updated #{format_duration(elapsed(fetched_at, now))} ago"

    if changed_at,
      do: updated <> " · last change #{format_duration(elapsed(changed_at, now))} ago",
      else: updated
  end

  @doc "Integers as-is, floats with two decimals, or an em dash for an unknown reading."
  @spec format_number(number() | nil) :: String.t()
  def format_number(nil), do: "—"
  def format_number(value) when is_integer(value), do: Integer.to_string(value)
  def format_number(value) when is_float(value), do: :erlang.float_to_binary(value, decimals: 2)

  @doc "Memory in gigabytes with one decimal, from mebibytes as the tools report them."
  @spec format_memory(non_neg_integer() | nil) :: String.t()
  def format_memory(nil), do: "—"
  def format_memory(megabytes), do: :erlang.float_to_binary(megabytes / 1024, decimals: 1)

  @doc "Free disk space against the minimum; `:unknown` without a reading or a minimum."
  @spec disk_level(Host.t()) :: :ok | :low | :unknown
  def disk_level(%Host{disk_available_mb: nil}), do: :unknown
  def disk_level(%Host{min_disk_mb: nil}), do: :unknown
  def disk_level(%Host{} = host) when host.disk_available_mb < host.min_disk_mb, do: :low
  def disk_level(%Host{}), do: :ok

  @doc "The disk the free space is on, never by its path."
  @spec disk_name(Host.t()) :: String.t()
  def disk_name(%Host{disk_configured: true}), do: "GRM_DISK_PATH disk"
  def disk_name(%Host{disk_windows: true}), do: "Windows drive"
  def disk_name(%Host{}), do: "runners' disk"

  @doc "Free disk space for a person: whole GiB, with one decimal below ten."
  @spec format_disk(non_neg_integer() | nil) :: String.t()
  def format_disk(nil), do: "Unavailable"
  def format_disk(megabytes) when megabytes < 10 * 1024, do: "#{format_memory(megabytes)} GiB"
  def format_disk(megabytes), do: "#{div(megabytes, 1024)} GiB"
end
