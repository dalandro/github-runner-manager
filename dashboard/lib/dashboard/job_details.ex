defmodule Dashboard.JobDetails do
  @moduledoc """
  Pure functions that turn what the job hook recorded about a slot holder's
  job (`Dashboard.Status.Job`) into what the job's detail view states: the
  pull request, the branch, the short commit, and links to the run, the pull
  request and the commit on the job's GitHub server.

  Every field may be unknown, and a filtered status document may replace names
  with aliases. A link is built only from parts that have the exact shape
  GitHub gives them, so an unknown or aliased value is shown as text, never
  linked, and nothing from the status document can make a link go elsewhere.
  Nothing here reads a clock or the network; `now` is an argument.
  """

  alias Dashboard.Estimate
  alias Dashboard.Status.{Job, SlotRecord}

  @default_server "https://github.com"
  @server ~r/\Ahttps?:\/\/[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?\z/
  @repository ~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/
  @run_id ~r/\A[0-9]+\z/
  # A full object id: SHA-1 or SHA-256. Anything shorter may be an alias.
  @sha ~r/\A([0-9a-fA-F]{40}|[0-9a-fA-F]{64})\z/
  @pull_request_ref ~r/\Arefs\/pull\/([1-9][0-9]*)\/(merge|head)\z/
  # Events that never belong to a pull request; any other may (an issue
  # comment on one, an aliased event), so a missing number there is unknown.
  @no_pull_request_events ~w(push schedule workflow_dispatch workflow_run repository_dispatch release merge_group)

  @type details :: %{
          repository: String.t() | nil,
          repository_url: String.t() | nil,
          workflow: String.t() | nil,
          job: String.t() | nil,
          run_id: String.t() | nil,
          run_attempt: non_neg_integer() | nil,
          run_url: String.t() | nil,
          pull_request: pos_integer() | :none | nil,
          pull_request_title: String.t() | nil,
          pull_request_url: String.t() | nil,
          branch: String.t() | nil,
          short_sha: String.t() | nil,
          commit_url: String.t() | nil,
          event: String.t() | nil,
          actor: String.t() | nil,
          runner: String.t() | nil
        }

  @doc "Expected progress for a job at the time of this reading."
  @spec estimate(SlotRecord.t(), non_neg_integer()) :: Estimate.t()
  def estimate(%SlotRecord{} = record, now),
    do: Estimate.estimate(record.job.recent_durations, times(record, now).elapsed)

  @doc "Whether the job has already taken longer than each of its recent runs."
  @spec slowest?(SlotRecord.t(), non_neg_integer()) :: boolean()
  def slowest?(%SlotRecord{} = record, now),
    do: Estimate.slowest?(record.job.recent_durations, times(record, now).elapsed)

  @doc """
  Everything the detail view shows about a slot holder's job. `pull_request`
  is `:none` when the event is one that never belongs to a pull request (a
  push, a manual or scheduled run), and `nil` when it is unknown. A record
  from before job records still names its repository: the slot label is the
  repository the hook registered.
  """
  @spec describe(SlotRecord.t()) :: details()
  def describe(%SlotRecord{job: %Job{} = job} = record) do
    repository = known_name(job.repository) || label_repository(record.label)
    base = base_url(job.server_url, repository)
    pull_request = pull_request(job)

    %{
      repository: repository,
      repository_url: base,
      workflow: known_name(job.workflow),
      job: known_name(job.job),
      run_id: job.run_id,
      run_attempt: job.run_attempt,
      run_url: link(base, "/actions/runs/", job.run_id, @run_id),
      pull_request: pull_request || no_pull_request(job.event),
      pull_request_title: known_name(job.pull_request_title),
      pull_request_url: pull_request && base && "#{base}/pull/#{pull_request}",
      branch: branch(job),
      short_sha: short_sha(job.sha),
      commit_url: link(base, "/commit/", job.sha, @sha),
      event: job.event,
      actor: job.actor,
      runner: job.runner
    }
  end

  @doc """
  What a job's row says about it: the job (or its workflow, when the job's name
  is unknown), and what it runs for, a pull request or else a branch. `nil`
  when neither is known.
  """
  @spec summary(SlotRecord.t()) :: %{job: String.t() | nil, subject: String.t() | nil} | nil
  def summary(%SlotRecord{job: %Job{} = job}) do
    summary = %{
      job: known_name(job.job) || known_name(job.workflow),
      subject: subject(job, pull_request(job))
    }

    if summary.job || summary.subject, do: summary
  end

  @doc """
  What tells a job from another job of the same repository: its name when known,
  and its ticket, which no other job has.
  """
  @spec job_and_ticket(SlotRecord.t()) :: String.t()
  def job_and_ticket(%SlotRecord{} = record) do
    case summary(record) do
      %{job: job} when is_binary(job) -> "#{job}, ticket #{record.ticket}"
      _unknown -> "ticket #{record.ticket}"
    end
  end

  defp subject(job, nil), do: branch(job)

  defp subject(%Job{pull_request_title: title}, number),
    do: Enum.join(["##{number}" | List.wrap(known_name(title))], " ")

  # A document from elsewhere (a relay push) may hold a blank name: unknown.
  defp known_name(nil), do: nil
  defp known_name(name), do: if(String.trim(name) != "", do: name)

  @doc """
  The pull request a job belongs to: the number the hook read from the event
  payload, else the one a pull request ref names (`refs/pull/7/merge`).
  """
  @spec pull_request(Job.t()) :: pos_integer() | nil
  def pull_request(%Job{pull_request: number}) when is_integer(number) and number > 0,
    do: number

  def pull_request(%Job{ref: ref}) when is_binary(ref) do
    case Regex.run(@pull_request_ref, ref) do
      [_ref, number, _kind] -> String.to_integer(number)
      nil -> nil
    end
  end

  def pull_request(_job), do: nil

  @doc """
  The branch the job runs for: a pull request's head branch, else the branch
  or tag its ref names. `nil` when unknown.
  """
  @spec branch(Job.t()) :: String.t() | nil
  def branch(%Job{head_ref: head}) when is_binary(head) and head != "", do: head
  def branch(%Job{ref: "refs/heads/" <> branch}) when branch != "", do: branch
  def branch(%Job{ref: "refs/tags/" <> tag}) when tag != "", do: tag <> " (tag)"
  def branch(_job), do: nil

  @doc """
  When the job reached the host (its start hook ran), when it last got its
  slot units (after the device, when it took them back), and how long it has
  been on the host. A queued record's own time stands in for an unknown
  arrival; a parked job's start is unknown, since its record's time moved on
  when it parked.
  """
  @spec times(SlotRecord.t(), non_neg_integer()) :: %{
          queued_at: non_neg_integer() | nil,
          started_at: non_neg_integer() | nil,
          elapsed: non_neg_integer() | nil
        }
  def times(%SlotRecord{kind: kind, since: since, job: %Job{queued_at: queued_at}}, now) do
    queued_at = queued_at || if(kind == :queued, do: since)
    started_at = if kind == :holding, do: since
    first = queued_at || started_at

    %{queued_at: queued_at, started_at: started_at, elapsed: first && max(now - first, 0)}
  end

  defp label_repository(label), do: if(repository?(label), do: label)

  defp base_url(server, repository) do
    server = server || @default_server

    if Regex.match?(@server, server) and repository?(repository),
      do: "#{server}/#{repository}"
  end

  # Segments of only dots pass the pattern but would walk up the server's paths.
  defp repository?(name) when is_binary(name) do
    Regex.match?(@repository, name) and
      not Enum.any?(String.split(name, "/"), &(String.trim(&1, ".") == ""))
  end

  defp repository?(_name), do: false

  defp short_sha(sha) when is_binary(sha),
    do: if(Regex.match?(@sha, sha), do: String.slice(sha, 0, 7))

  defp short_sha(_sha), do: nil

  defp link(nil, _path, _value, _shape), do: nil
  defp link(_base, _path, nil, _shape), do: nil

  defp link(base, path, value, shape),
    do: if(Regex.match?(shape, value), do: base <> path <> value)

  defp no_pull_request(event) when event in @no_pull_request_events, do: :none
  defp no_pull_request(_event), do: nil
end
