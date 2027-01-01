defmodule Dashboard.GitHubWaiting do
  @moduledoc """
  Counts the jobs GitHub is holding because no runner has taken them yet. They
  have not reached this host, so `grm-status` cannot know about them. A job
  that has reached it is `in_progress` to GitHub, even while it waits for
  slots here. GitHub's count is minutes old, though, so a job a runner took
  since then is in both counts: the page shows them apart, with this one's age,
  and never adds them.

  Pure functions: `Dashboard.GitHubWaiting.Client` asks GitHub and
  `Dashboard.GitHubWaiting.Poller` decides when.
  """

  alias Dashboard.GitHubWaiting.Client

  # A queued job sits in a run that is queued, or in progress with other jobs.
  @run_statuses ~w(queued in_progress)
  @page 100
  @max_requests 150
  @max_age_seconds 600

  @typedoc "What the poller last learned, and when (epoch seconds)."
  @type reading :: :asking | {:ok, count(), non_neg_integer()} | :unavailable

  @typedoc "What the page may say now; `nil` when the count is switched off."
  @type current ::
          nil
          | :asking
          | :unavailable
          | %{
              waiting: non_neg_integer() | nil,
              uncounted: [String.t()],
              age: non_neg_integer()
            }

  @typedoc """
  `waiting` leaves out the jobs of `uncounted`, the runners whose line names no
  labels; it is `nil` when that is every runner.
  """
  @type count :: %{
          waiting: non_neg_integer() | nil,
          uncounted: [String.t()],
          requests: non_neg_integer()
        }
  @type error ::
          Client.error()
          | :no_runners
          | :incomplete
          | :too_many_repositories
          | :too_many_runs
          | {:bad_runner, String.t()}

  @doc "A reading as of `now`: one older than ten minutes no longer counts."
  @spec current(reading() | nil, non_neg_integer()) :: current()
  def current({:ok, _count, at}, now) when now - at > @max_age_seconds, do: :unavailable

  def current({:ok, %{waiting: waiting, uncounted: uncounted}, at}, now),
    do: %{waiting: waiting, uncounted: uncounted, age: max(now - at, 0)}

  def current(reading, _now), do: reading

  @doc """
  Counts queued jobs that one of `runners` could take. `runners` are
  `GRM_RUNNERS` lines; a runner can take a job when it has every label the job
  asks for. `implied` are the labels GitHub gives a runner by itself. A line
  without labels says nothing about which jobs its runner takes, so that runner
  is named in `uncounted`. The first
  failed request, or a list longer than one page, ends the count: part of an
  answer would read as a smaller queue.
  """
  @spec count([String.t()], [String.t()], (String.t() -> {:ok, map()} | {:error, Client.error()})) ::
          {:ok, count()} | {:error, error()}
  def count([], _implied, _get), do: {:error, :no_runners}

  def count(runners, implied, get) do
    {labelled, unlabelled} = Enum.split_with(runners, &(own_labels(&1) != []))

    # All lines are read first, so a malformed one is reported either way.
    with {:ok, _all} <- repositories(runners, implied),
         {:ok, repositories} <- repositories(labelled, implied),
         for_runs = map_size(repositories) * length(@run_statuses),
         :ok <- within_budget(for_runs, :too_many_repositories),
         {:ok, runs} <- runs(Map.keys(repositories), get),
         requests = for_runs + length(runs),
         :ok <- within_budget(requests, :too_many_runs),
         {:ok, jobs} <- jobs(runs, get) do
      waiting =
        for {repository, job} <- jobs,
            job["status"] == "queued",
            labels = labels(job["labels"]),
            Enum.any?(repositories[repository], &MapSet.subset?(labels, &1)),
            uniq: true,
            do: job["id"]

      {:ok,
       %{
         waiting: if(labelled != [], do: length(waiting)),
         uncounted: Enum.map(unlabelled, &(&1 |> String.split() |> hd())),
         requests: requests
       }}
    end
  end

  # A `GRM_RUNNERS` line: name, owner/repository, units, comma-separated labels.
  defp own_labels(line),
    do: line |> String.split() |> Enum.at(3, "") |> String.split(",", trim: true)

  # Each repository with the label sets of its runners.
  defp repositories(runners, implied) do
    collect(runners, fn line ->
      with [_name, repository | _rest] <- String.split(line),
           true <- repository =~ ~r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z} do
        {:ok, [{String.downcase(repository), labels(own_labels(line) ++ implied)}]}
      else
        _malformed -> {:error, {:bad_runner, line}}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))}
      error -> error
    end
  end

  defp runs(repositories, get) do
    queries = for repository <- repositories, status <- @run_statuses, do: {repository, status}

    with {:ok, runs} <-
           collect(queries, fn {repository, status} ->
             path = "/repos/#{repository}/actions/runs?per_page=#{@page}&page=1&status=#{status}"

             with {:ok, runs} <- page(get, path, "workflow_runs"),
                  do: {:ok, Enum.map(runs, &{repository, &1["id"]})}
           end),
         do: {:ok, Enum.uniq(runs)}
  end

  defp jobs(runs, get) do
    collect(runs, fn {repository, id} ->
      path = "/repos/#{repository}/actions/runs/#{id}/jobs?per_page=#{@page}&page=1"

      with {:ok, jobs} <- page(get, path, "jobs"), do: {:ok, Enum.map(jobs, &{repository, &1})}
    end)
  end

  defp page(get, path, key) do
    case get.(path) do
      {:ok, %{^key => entries, "total_count" => total}} when is_list(entries) ->
        if length(entries) >= total, do: {:ok, entries}, else: {:error, :incomplete}

      {:ok, _other} ->
        {:error, :bad_reply}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Checked before the requests it is about, so nothing is spent on a count
  # that cannot be finished.
  defp within_budget(requests, reason) when requests > @max_requests, do: {:error, reason}
  defp within_budget(_requests, _reason), do: :ok

  # Everything `fun` finds, or the first error.
  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, found} ->
      case fun.(item) do
        {:ok, more} -> {:cont, {:ok, found ++ more}}
        error -> {:halt, error}
      end
    end)
  end

  defp labels(labels), do: MapSet.new(labels || [], &String.downcase/1)
end
