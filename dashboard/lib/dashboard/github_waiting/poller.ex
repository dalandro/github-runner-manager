defmodule Dashboard.GitHubWaiting.Poller do
  @moduledoc """
  Asks GitHub how many jobs it is holding and publishes the answer on the
  status topic as `{:github_waiting, reading}`. Started only when
  `GRM_GITHUB_TOKEN_FILE` is set.

  Like `Dashboard.Poller`, each count runs in a supervised task with a
  deadline, one at a time, so a slow GitHub delays neither a page nor the
  host's own readings. Unlike it, a failure replaces the last count: the page
  then says GitHub could not be asked.

  The wait between counts is two minutes, and longer after a count that took
  many requests, so a working count never passes 2,000 requests an hour.
  Failures double the wait up to 15 minutes; a rate limit is waited out in full,
  however long GitHub says.

  Options: `:count`, a function of no arguments (required); `:interval`,
  `:max_backoff` and `:deadline` in milliseconds; `:name`.
  """

  use GenServer

  require Logger

  alias Dashboard.{GitHubWaiting, Poller}
  alias Dashboard.GitHubWaiting.Client

  @ms_per_request div(3_600_000, 2_000)
  # The longest wait a timer takes, about 49 days.
  @max_timer_ms 4_294_967_295

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options),
    do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  @doc "The latest reading, or `nil` when the count is switched off. Never waits for GitHub."
  @spec reading(GenServer.server()) :: GitHubWaiting.reading() | nil
  def reading(server \\ __MODULE__) do
    if GenServer.whereis(server), do: GenServer.call(server, :reading)
  end

  @doc "The options for `start_link/1` from the application's `:github_waiting` settings."
  @spec options(keyword()) :: keyword()
  def options(settings) do
    base = settings |> Keyword.fetch!(:api_url) |> Client.base_url!()
    token_file = Keyword.fetch!(settings, :token_file)
    runners = Keyword.fetch!(settings, :runners)
    get = &Client.get(base, token_file, &1)

    [count: fn -> GitHubWaiting.count(runners, implied_labels(), get) end]
  end

  # GitHub labels every runner with these itself.
  defp implied_labels do
    architecture =
      case to_string(:erlang.system_info(:system_architecture)) do
        "x86_64" <> _rest -> "x64"
        "aarch64" <> _rest -> "arm64"
        "arm" <> _rest -> "arm"
        other -> other
      end

    ["self-hosted", "linux", architecture]
  end

  @impl true
  def init(options) do
    state = %{
      count: Keyword.fetch!(options, :count),
      interval: Keyword.get(options, :interval, 120_000),
      max_backoff: Keyword.get(options, :max_backoff, 900_000),
      # A second for each of the 150 requests the largest count may take.
      deadline: Keyword.get(options, :deadline, 150_000),
      reading: :asking,
      failures: 0,
      # What the last count failed on, in words; `nil` after a good one.
      problem: nil,
      task: nil
    }

    {:ok, state, {:continue, :count}}
  end

  @impl true
  def handle_continue(:count, state), do: {:noreply, start_count(state)}

  @impl true
  def handle_call(:reading, _from, state), do: {:reply, state.reading, state}

  @impl true
  def handle_info(:count, state), do: {:noreply, start_count(state)}

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, finish(state, {:error, :crashed})}

  def handle_info({:deadline, ref}, %{task: %Task{ref: ref} = task} = state) do
    result =
      case Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        _killed_or_exited -> {:error, :timeout}
      end

    {:noreply, finish(state, result)}
  end

  # A deadline for a count that already finished, or a late task message.
  def handle_info(_message, state), do: {:noreply, state}

  defp start_count(%{task: nil} = state) do
    task = Task.Supervisor.async_nolink(Dashboard.TaskSupervisor, state.count)
    Process.send_after(self(), {:deadline, task.ref}, state.deadline)
    %{state | task: task}
  end

  defp start_count(state), do: state

  defp finish(state, result) do
    now = System.system_time(:second)

    {reading, failures} =
      case result do
        {:ok, count} ->
          {{:ok, count, now}, 0}

        {:error, _reason} ->
          {:unavailable, state.failures + 1}
      end

    # Each reason once: a second failure can have another cause than the first.
    problem =
      case result do
        {:error, reason} -> describe(reason)
        {:ok, _count} -> nil
      end

    if problem && problem != state.problem, do: Logger.warning("GitHub not asked: " <> problem)

    Phoenix.PubSub.broadcast(Dashboard.PubSub, Poller.topic(), {:github_waiting, reading})
    Process.send_after(self(), :count, delay(state, result, failures, now))
    %{state | reading: reading, failures: failures, problem: problem, task: nil}
  end

  @doc "Milliseconds until the next count, after `result` as the `failures`th failure in a row."
  @spec delay(map(), term(), non_neg_integer(), non_neg_integer()) :: pos_integer()
  def delay(%{interval: interval}, {:ok, %{requests: requests}}, _failures, _now),
    do: max(interval, requests * @ms_per_request)

  def delay(state, {:error, reason}, failures, now) do
    backoff = Poller.delay(state.interval, state.max_backoff, failures)

    case reason do
      {:rate_limited, until} when is_integer(until) ->
        max(backoff, min((until - now + 1) * 1_000, @max_timer_ms))

      _other ->
        backoff
    end
  end

  defp describe(:no_token),
    do: "GRM_GITHUB_TOKEN_FILE is not a one-line token in a file with mode 600"

  defp describe({:http, 401, _path}), do: "it refused the token (expired or revoked?)"

  defp describe({:http, code, path}),
    do: "HTTP #{code} for #{path} (does the token cover this repository?)"

  defp describe({:rate_limited, _until}), do: "its rate limit is reached"
  defp describe({:bad_runner, line}), do: "no owner/repository in this runner: #{line}"
  defp describe(:incomplete), do: "a repository has over 100 runs, or a run over 100 jobs"
  defp describe(:no_runners), do: "GRM_RUNNERS lists no runners"
  defp describe(:too_many_repositories), do: "GRM_RUNNERS names more than 75 repositories"
  defp describe(:too_many_runs), do: "too many active runs to look through"
  defp describe(reason), do: "#{reason}"
end
