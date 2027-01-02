#!/usr/bin/env bats
load helpers

@test "hooks require a worker or explicit holder and use configured units" {
  GRM_WORKER_COMM=no-such-worker run "$GRM_ROOT/hooks/job-started.sh"
  [ "$status" -eq 2 ]
  [[ $output == *'job hook'* ]]
  start_holder
  export GRM_JOB_UNITS=2 GITHUB_REPOSITORY=org/repo-a
  "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  run "$GRM_ROOT/bin/job-slots" status --raw
  [[ $output == *'2 org/repo-a'* ]]
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  ! has_record holding "$holder"
}

@test "hooks resolve symlinks to the installation" {
  start_holder
  ln -s "$GRM_ROOT/hooks/job-started.sh" "$BATS_TEST_TMPDIR/start"
  GRM_JOB_UNITS=1 "$BATS_TEST_TMPDIR/start" --holder "$holder"
  has_record holding "$holder"
}

# A config with the GRM_JOB_WEIGHTS lines $@.
write_job_weights() {
  export GRM_CONFIG=$BATS_TEST_TMPDIR/config.env
  { echo 'GRM_JOB_WEIGHTS=('; printf '  "%s"\n' "$@"; echo ')'; } > "$GRM_CONFIG"
}

# Runs the start hook for a new $holder as job $1 of $2 (org/repo-a), on a runner
# installed with 2 units. Its output is in $output, its units in $units.
start_weighted_job() {
  start_holder
  GRM_JOB_UNITS=2 GITHUB_REPOSITORY=${2-org/repo-a} GITHUB_JOB=$1 run "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  [ "$status" -eq 0 ]
  units=$("$GRM_ROOT/bin/job-slots" status --raw | awk -v holder="$holder" '$3 == holder {print $7}')
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
}

@test "a job takes its weight from the config, other jobs the runner's units" {
  write_job_weights 'org/repo-b lint 4' 'org/repo-a lint 1' 'org/repo-a build-apk 3'
  start_weighted_job lint
  [ "$units" -eq 1 ]
  [[ $output != *'::warning::'* ]]
  start_weighted_job build-apk
  [ "$units" -eq 3 ]
  for job in test lint-all LINT ''; do
    start_weighted_job "$job"
    [ "$units" -eq 2 ]
  done
}

@test "a changed weight applies to the next job" {
  write_job_weights 'org/repo-a lint 1'
  start_weighted_job lint
  [ "$units" -eq 1 ]
  write_job_weights 'org/repo-a lint 3'
  start_weighted_job lint
  [ "$units" -eq 3 ]
  : > "$GRM_CONFIG"
  start_weighted_job lint
  [ "$units" -eq 2 ]
  [[ $output != *'::warning::'* ]]
}

@test "a weight applies whatever the case of the repository, and never to a job without one" {
  write_job_weights 'Org/Repo-A lint 1' ''
  start_weighted_job lint
  [ "$units" -eq 1 ]
  start_weighted_job lint ''
  [ "$units" -eq 2 ]
  [[ $output != *'::warning::'* ]]
}

@test "a weight above the capacity warns and becomes the capacity" {
  write_job_weights 'org/repo-a lint 20' 'org/repo-a build-apk 4'
  start_weighted_job lint
  [ "$units" -eq 4 ]
  [[ $output == *'::warning::job-started: GRM_JOB_WEIGHTS: "org/repo-a lint 20" is above the capacity; using 4'* ]]
  start_weighted_job build-apk
  [ "$units" -eq 4 ]
  [[ $output != *'::warning::'* ]]
}

@test "weights that are no Bash list, as with Windows line ends, warn without naming them" {
  write_job_weights 'org/secret lint 1' 'org/repo-a lint 1'
  sed -i 's/$/\r/' "$GRM_CONFIG"
  start_weighted_job lint
  [ "$units" -eq 2 ]
  [[ $output == *'::warning::job-started: GRM_JOB_WEIGHTS is not a list'* && $output != *secret* ]]
}

@test "a weight that cannot be used warns, falls back and never fails the job" {
  for line in 'org/repo-a lint 0' 'org/repo-a lint -1' 'org/repo-a lint two' 'org/repo-a lint 1.5' \
    'org/repo-a lint' 'org/repo-a lint 1 2' 'org/repo-a lint x[0]'; do
    write_job_weights "$line"
    start_weighted_job lint
    [ "$units" -eq 2 ]
    [[ $output == *"::warning::job-started: GRM_JOB_WEIGHTS: ignoring \"$line\""* ]]
  done
}

@test "a bad weight line leaves the others working and stays out of other repositories' logs" {
  write_job_weights 'org/secret lint none' 'org/repo-a build-apk none' '' 'org/repo-a lint 1'
  start_weighted_job lint
  [ "$units" -eq 1 ]
  [[ $output == *'org/repo-a build-apk none'* && $output != *org/secret* ]]
}

@test "the first of two lines for one job counts" {
  write_job_weights 'org/repo-a lint 1' 'org/repo-a lint 3'
  start_weighted_job lint
  [ "$units" -eq 1 ]
}

@test "a job's own weight is what it parks, takes back and shows" {
  write_job_weights 'org/repo-a maestro 3'
  start_holder
  GRM_JOB_UNITS=1 GITHUB_REPOSITORY=org/repo-a GITHUB_JOB=maestro "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  "$GRM_ROOT/bin/job-slots" park --holder "$holder"
  run "$GRM_ROOT/bin/job-slots" status --raw
  [[ $output == *"parked 1 $holder "*' 3 org/repo-a '* ]]
  "$GRM_ROOT/bin/job-slots" unpark --holder "$holder"
  GRM_SYSTEMCTL=true run "$GRM_ROOT/bin/grm-status" --json
  [[ $output == *'"kind": "holding", "ticket": 1, "holder_pid": '"$holder"', "units": 3,'* ]]
}

# Runs the start hook for $holder with the variables a pull request job sees.
start_pull_request_job() {
  GRM_JOB_UNITS=1 GITHUB_REPOSITORY=org/repo-a GITHUB_WORKFLOW='CI checks' GITHUB_JOB=test \
    GITHUB_RUN_ID=1001 GITHUB_RUN_ATTEMPT=2 GITHUB_REF=refs/pull/7/merge GITHUB_HEAD_REF=feature/x \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_EVENT_NAME=pull_request \
    GITHUB_ACTOR=dev-one RUNNER_NAME=repo-a-1 GITHUB_SERVER_URL=https://github.com \
    env "$@" "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
}

@test "the start hook records the job for the status views and completion removes it" {
  start_holder
  start_pull_request_job
  record=$GRM_STATE_DIR/jobs/$holder
  # shellcheck source=lib/common.sh
  source "$GRM_ROOT/lib/common.sh"
  [ "$(head -n 1 "$record")" = "start $(get_start_time "$holder")" ]
  [[ $(sed -n 's/^queued_at //p' "$record") =~ ^[0-9]+$ ]]
  [ "$(grep -v -e '^start ' -e '^queued_at ' -e '^arrived ' -e '^waited ' -e '^units ' "$record")" = "$(cat <<'RECORD'
repository org/repo-a
workflow CI checks
job test
run_id 1001
run_attempt 2
ref refs/pull/7/merge
head_ref feature/x
sha 0123456789abcdef0123456789abcdef01234567
event pull_request
actor dev-one
runner repo-a-1
server_url https://github.com
RECORD
)" ]
  has_record holding "$holder"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ ! -e "$record" ]
  ! has_record holding "$holder"
}

@test "the start hook records only what the job has, on one line per field" {
  start_holder
  GRM_JOB_UNITS=1 GITHUB_REPOSITORY=org/repo-a GITHUB_WORKFLOW=$'two\nlines' "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  [ "$(grep -v -e '^start ' -e '^queued_at ' -e '^arrived ' -e '^waited ' -e '^units ' "$GRM_STATE_DIR/jobs/$holder")" = $'repository org/repo-a\nworkflow two lines' ]
}

@test "the start hook takes the pull request number and title from the event payload" {
  command -v python3 > /dev/null || skip 'python3 reads the event payload'
  start_holder
  printf '{"number": 7, "pull_request": {"number": 7, "title": "Add \\"quoted\\" text\\nand more", "milestone": {"title": "not this"}}}' > "$BATS_TEST_TMPDIR/event.json"
  start_pull_request_job GITHUB_EVENT_PATH="$BATS_TEST_TMPDIR/event.json"
  grep -qx 'pull_request 7' "$GRM_STATE_DIR/jobs/$holder"
  grep -qx 'pull_request_title Add "quoted" text and more' "$GRM_STATE_DIR/jobs/$holder"
}

@test "a payload without a pull request, or not JSON at all, records neither and still admits" {
  start_holder; first=$holder
  printf '{"ref": "refs/heads/main", "pull_request": {"title": ["not", "text"]}}' > "$BATS_TEST_TMPDIR/push.json"
  start_pull_request_job GITHUB_EVENT_PATH="$BATS_TEST_TMPDIR/push.json"
  start_holder; second=$holder
  printf 'not json' > "$BATS_TEST_TMPDIR/broken.json"
  start_pull_request_job GITHUB_EVENT_PATH="$BATS_TEST_TMPDIR/broken.json"
  ! grep -q '^pull_request' "$GRM_STATE_DIR/jobs/$first" "$GRM_STATE_DIR/jobs/$second"
  has_record holding "$first"
  has_record holding "$second"
}

@test "a record left by a job whose completion hook never ran goes at the next start" {
  start_holder; gone=$holder
  start_pull_request_job
  kill "$gone"; wait "$gone" || true
  start_holder
  start_pull_request_job
  [ ! -e "$GRM_STATE_DIR/jobs/$gone" ]
  [ -f "$GRM_STATE_DIR/jobs/$holder" ]
}

@test "a job record that cannot be written does not stop the job" {
  start_holder
  mkdir -p "$GRM_STATE_DIR"
  : > "$GRM_STATE_DIR/jobs"
  start_pull_request_job
  has_record holding "$holder"
}

@test "job records never follow a symlinked jobs directory" {
  start_holder
  mkdir -p "$GRM_STATE_DIR" "$BATS_TEST_TMPDIR/elsewhere"
  : > "$BATS_TEST_TMPDIR/elsewhere/1"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$GRM_STATE_DIR/jobs"
  start_pull_request_job
  has_record holding "$holder"
  [ "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" = 1 ]
  "$GRM_ROOT/hooks/job-completed.sh" --holder 1
  [ -f "$BATS_TEST_TMPDIR/elsewhere/1" ]
}

@test "a directory at a record's path is left alone and leaves no partial record" {
  start_holder
  mkdir -p "$GRM_STATE_DIR/jobs/$holder"
  start_pull_request_job
  has_record holding "$holder"
  [ -z "$(ls -A "$GRM_STATE_DIR/jobs/$holder")" ]
  [ -z "$(find "$GRM_STATE_DIR/jobs" -maxdepth 1 -name '.record.*')" ]
}

@test "reaping only touches records named by a pid" {
  start_holder
  mkdir -p "$GRM_STATE_DIR/jobs"
  : > "$GRM_STATE_DIR/jobs/1notapid"
  start_pull_request_job
  [ -f "$GRM_STATE_DIR/jobs/1notapid" ]
}

@test "a temporary record left by a hook killed mid-write goes once it is old" {
  start_holder
  mkdir -p "$GRM_STATE_DIR/jobs"
  : > "$GRM_STATE_DIR/jobs/.record.old"
  touch -d '2 minutes ago' "$GRM_STATE_DIR/jobs/.record.old"
  : > "$GRM_STATE_DIR/jobs/.record.new"
  start_pull_request_job
  [ ! -e "$GRM_STATE_DIR/jobs/.record.old" ]
  [ -e "$GRM_STATE_DIR/jobs/.record.new" ]
}

# Moves the job's arrival on the host back by $1 seconds.
arrived_ago() {
  sed -i "s/^queued_at .*/queued_at $(($(date +%s) - $1))/" "$GRM_STATE_DIR/jobs/$holder"
}

@test "the completion hook keeps how long the job was on the host, for estimates" {
  start_holder
  start_pull_request_job
  arrived_ago 125
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  run cat "$GRM_STATE_DIR/durations.log"
  [[ $output =~ ^[0-9]+\ 12[5-9]\ org/repo-a\ test\ CI\ checks$ ]]
}

@test "no duration is kept without a whole record, for a reused pid, or with GRM_DURATIONS_MAX=0" {
  start_holder
  GRM_JOB_UNITS=1 GITHUB_REPOSITORY=org/repo-a GITHUB_JOB=test "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  start_holder
  start_pull_request_job
  sed -i '1s/.*/start 1/' "$GRM_STATE_DIR/jobs/$holder"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  start_holder
  start_pull_request_job
  GRM_DURATIONS_MAX=0 "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ ! -s "$GRM_STATE_DIR/durations.log" ]
  ! has_record holding "$holder"
}

@test "the duration log is bounded and keeps the newest entries" {
  for seconds in 100 200 300 400 500; do
    start_holder
    start_pull_request_job
    arrived_ago "$seconds"
    GRM_DURATIONS_MAX=2 "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  done
  # Cut back to the newest two once past twice that, like the event log.
  [ "$(awk '{printf "%d ", $2 / 100}' "$GRM_STATE_DIR/durations.log")" = '4 5 ' ]
}

@test "a duration log that cannot be written never fails the completion hook" {
  start_holder
  start_pull_request_job
  mkdir -p "$GRM_STATE_DIR/durations.log"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  ! has_record holding "$holder"
}

@test "a held duration log lock drops the duration instead of holding up the release" {
  start_holder
  start_pull_request_job
  : > "$GRM_STATE_DIR/durations.lock"
  flock "$GRM_STATE_DIR/durations.lock" sleep 300 < /dev/null > /dev/null 2>&1 3>&- &
  processes+=("$!")
  wait_for is_locked "$GRM_STATE_DIR/durations.lock"
  SECONDS=0
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  ((SECONDS <= 3))
  ! has_record holding "$holder"
  [ ! -s "$GRM_STATE_DIR/durations.log" ]
}

# A tool cache with flyctl versions $@, each as <version>/x86_64 plus x86_64.complete.
make_flyctl_cache() {
  local version
  export RUNNER_TOOL_CACHE=$BATS_TEST_TMPDIR/_tool
  for version in "$@"; do
    mkdir -p "$RUNNER_TOOL_CACHE/flyctl/$version/x86_64"
    : > "$RUNNER_TOOL_CACHE/flyctl/$version/x86_64.complete"
  done
}

@test "the completion hook keeps only the newest flyctl, by version order, and other tools alone" {
  start_holder
  GRM_JOB_UNITS=1 "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  make_flyctl_cache 0.5.9 0.5.10 0.4.40
  mkdir -p "$RUNNER_TOOL_CACHE/node/18.1.0/x64" "$RUNNER_TOOL_CACHE/flyctl/notes"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ "$(ls "$RUNNER_TOOL_CACHE/flyctl")" = $'0.5.10\nnotes' ]
  [ -f "$RUNNER_TOOL_CACHE/flyctl/0.5.10/x86_64.complete" ]
  [ -d "$RUNNER_TOOL_CACHE/node/18.1.0/x64" ]
  ! has_record holding "$holder"
}

@test "a missing or unset tool cache does not stop the completion hook" {
  start_holder
  GRM_JOB_UNITS=1 "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  RUNNER_TOOL_CACHE="$BATS_TEST_TMPDIR/none" "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  ! has_record holding "$holder"
  start_holder
  GRM_JOB_UNITS=1 "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  env -u RUNNER_TOOL_CACHE "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  ! has_record holding "$holder"
}

@test "a flyctl folder that is a symlink is not followed" {
  start_holder
  GRM_JOB_UNITS=1 "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  export RUNNER_TOOL_CACHE=$BATS_TEST_TMPDIR/_tool
  mkdir -p "$RUNNER_TOOL_CACHE" "$BATS_TEST_TMPDIR/elsewhere/0.1.0" "$BATS_TEST_TMPDIR/elsewhere/0.2.0"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$RUNNER_TOOL_CACHE/flyctl"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ "$(ls "$BATS_TEST_TMPDIR/elsewhere")" = $'0.1.0\n0.2.0' ]
}

@test "a failing delete never stops the slot being released" {
  start_holder
  GRM_JOB_UNITS=1 "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  make_flyctl_cache 0.5.9 0.5.10
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/rm"
  chmod +x "$BATS_TEST_TMPDIR/bin/rm"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ -d "$RUNNER_TOOL_CACHE/flyctl/0.5.9" ]
  ! has_record holding "$holder"
}

# A runner folder with logs, and $holder as its worker, admitted to a slot.
start_worker_with_logs() {
  runner=$BATS_TEST_TMPDIR/runner
  mkdir -p "$runner/bin" "$runner/_diag/pages" "$runner/_work/repo"
  # Bash, not sleep: some coreutils refuse to run under another name.
  cp "$BASH" "$runner/bin/Runner.Worker"
  "$runner/bin/Runner.Worker" -c 'sleep 300; :' 3>&- &
  holder=$!
  processes+=("$holder")
  until [[ $(< "/proc/$holder/comm") == Runner.Worker ]]; do sleep 0.01; done
  GRM_JOB_UNITS=1 "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  touch -d '40 days ago' "$runner/_diag/Worker_old.log" "$runner/_diag/pages/old.log" "$runner/_work/repo/old.log"
  touch -d '10 days ago' "$runner/_diag/Worker_recent.log"
  touch "$runner/_diag/Worker_now.log"
}

runner_logs() { (cd "$runner/_diag" && find . ! -type d | sort | xargs); }

@test "the completion hook deletes its runner's old logs and nothing else" {
  start_worker_with_logs
  touch -d '15 days ago' "$runner/_diag/Worker_fortnight.log"
  touch -d '40 days ago' "$BATS_TEST_TMPDIR/outside.log"
  ln -s "$BATS_TEST_TMPDIR/outside.log" "$runner/_diag/link.log"
  touch -h -d '40 days ago' "$runner/_diag/link.log"
  mkdir "$BATS_TEST_TMPDIR/outside"
  touch -d '40 days ago' "$BATS_TEST_TMPDIR/outside/old.log"
  ln -s "$BATS_TEST_TMPDIR/outside" "$runner/_diag/folder"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ "$(runner_logs)" = './Worker_now.log ./Worker_recent.log ./folder ./link.log' ]
  [ -e "$BATS_TEST_TMPDIR/outside.log" ]
  [ -e "$BATS_TEST_TMPDIR/outside/old.log" ]
  [ -e "$runner/_work/repo/old.log" ]
  ! has_record holding "$holder"
}

@test "the age of deleted runner logs can be changed, and 0 or a bad value keeps them all" {
  start_worker_with_logs
  for days in 0 2w; do
    GRM_RUNNER_LOG_DAYS=$days "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
    [ "$(runner_logs)" = './Worker_now.log ./Worker_old.log ./Worker_recent.log ./pages/old.log' ]
  done
  GRM_RUNNER_LOG_DAYS=7 "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ "$(runner_logs)" = ./Worker_now.log ]
}

@test "logs written since the running job began are kept, however old" {
  start_worker_with_logs
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho %s\n' "$((35 * 86400))" > "$BATS_TEST_TMPDIR/bin/ps"
  chmod +x "$BATS_TEST_TMPDIR/bin/ps"
  touch -d '33 days ago' "$runner/_diag/Worker_this_job.log"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ "$(runner_logs)" = './Worker_now.log ./Worker_recent.log ./Worker_this_job.log' ]
}

@test "a linked log folder, or a holder that is no runner worker, deletes nothing" {
  start_worker_with_logs
  mv "$runner/_diag" "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$runner/_diag"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ -e "$BATS_TEST_TMPDIR/elsewhere/Worker_old.log" ]
  ! has_record holding "$holder"
  rm "$runner/_diag"
  mv "$BATS_TEST_TMPDIR/elsewhere" "$runner/_diag"
  stop_tree "$holder"
  cp "$runner/bin/Runner.Worker" "$runner/bin/other"
  "$runner/bin/other" -c 'sleep 300; :' 3>&- &
  holder=$!
  processes+=("$holder")
  until [[ $(< "/proc/$holder/comm") == other ]]; do sleep 0.01; done
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ -e "$runner/_diag/Worker_old.log" ]
}

# Gives $holder the cgroup of an installed runner unit that used $1 CPU seconds.
fake_unit_cpu() {
  export GRM_PROC="$BATS_TEST_TMPDIR/proc" GRM_CGROUP="$BATS_TEST_TMPDIR/cgroup"
  local unit=${2:-/user.slice/grm-runner-repo-a.service}
  mkdir -p "$GRM_PROC/$holder" "$GRM_CGROUP$unit"
  printf '0::%s\n' "$unit" > "$GRM_PROC/$holder/cgroup"
  printf 'usage_usec %s000000\nuser_usec 1\n' "$1" > "$GRM_CGROUP$unit/cpu.stat"
}

# Replaces when the job arrived and what the gates noted in its record: $1 is
# how many seconds ago it arrived, the others "NOTE KIND AGO [WAITER]". Keep
# them short: a fresh CI machine has not been up for long.
set_times() {
  local record=$GRM_STATE_DIR/jobs/$holder now note kind ago waiter
  read -r now _ < /proc/uptime
  now=${now%.*}
  sed -i "/^waiting /d; /^waited /d; s/^arrived .*/arrived $((now - $1))/" "$record"
  for note in "${@:2}"; do
    read -r note kind ago waiter <<< "$note"
    printf '%s\n' "$note $kind $((now - ago))${waiter:+ $waiter}" >> "$record"
  done
}

@test "the completion hook keeps one history line per job, with its working time apart from its waits" {
  start_holder
  fake_unit_cpu 100
  start_pull_request_job
  # 5 s for slots, 10 for the device, 3 to get the slots back, 2 for load.
  set_times 50 'waited slots 45' 'waiting device 40 7' 'waited device 30 7' 'waiting unpark 30 7' \
    'waited unpark 27 7' 'waiting load 25 8' 'waited load 23 8'
  fake_unit_cpu 340
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  run cat "$GRM_STATE_DIR/history.log"
  [[ $output =~ ^[0-9]+\ org/repo-a\ test\ 1001\ 2\ pull_request\ feature/x\ 3[0-9]\ 20\ 5\ 3\ 10\ 2\ 1\ 240\ -\ CI\ checks$ ]]
}

@test "waits at the same time count once, of different kinds or the same" {
  start_holder
  start_pull_request_job GITHUB_HEAD_REF= GITHUB_REF=refs/heads/main
  set_times 50 'waited slots 50' 'waiting load 45 7' 'waiting device 40 8' 'waited load 35 7' \
    'waiting device 33 9' 'waited device 30 8' 'waited device 25 9'
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  run cat "$GRM_STATE_DIR/history.log"
  [[ $output =~ ^[0-9]+\ org/repo-a\ test\ 1001\ 2\ pull_request\ main\ 3[0-9]\ 20\ 0\ 0\ 15\ 10\ 1\ -\ -\ CI\ checks$ ]]
}

@test "a wait that never ended leaves the working time unknown, not wrong" {
  start_holder
  start_pull_request_job
  set_times 50 'waited slots 50' 'waiting device 10 7'
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ "$(cut -d ' ' -f 8-9 "$GRM_STATE_DIR/history.log")" = '- -' ]
}

@test "a wall clock that steps back does not touch the times in the history" {
  start_holder
  start_pull_request_job
  set_times 20 'waited slots 15'
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho 1000\n' > "$BATS_TEST_TMPDIR/bin/date"
  chmod +x "$BATS_TEST_TMPDIR/bin/date"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [[ $(< "$GRM_STATE_DIR/history.log") =~ ^1000\ .*\ feature/x\ 1[5-9]\ 5\ 5\ 0\ 0\ 0\ 1\  ]]
}

@test "history has no CPU figure from outside a runner unit or from a restarted one" {
  for unit in /user.slice/session.scope /user.slice/grm-runner-repo-a.service; do
    start_holder
    fake_unit_cpu 100 "$unit"
    start_pull_request_job
    fake_unit_cpu 90 "$unit"
    "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
    [ "$(tail -n 1 "$GRM_STATE_DIR/history.log" | cut -d ' ' -f 15)" = - ]
  done
}

@test "a job that was never admitted leaves no history, and GRM_HISTORY_MAX bounds it or turns it off" {
  start_holder
  start_pull_request_job
  sed -i '/^units /d' "$GRM_STATE_DIR/jobs/$holder"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ ! -s "$GRM_STATE_DIR/history.log" ]
  for run in 1 2 3 4 5; do
    start_pull_request_job GITHUB_RUN_ID="$run"
    GRM_HISTORY_MAX=2 "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  done
  [ "$(cut -d ' ' -f 4 "$GRM_STATE_DIR/history.log" | xargs)" = '4 5' ]
  rm "$GRM_STATE_DIR/history.log"
  start_pull_request_job
  GRM_HISTORY_MAX=0 "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ ! -s "$GRM_STATE_DIR/history.log" ]
}

@test "a history line that cannot be written is counted and never fails the completion hook" {
  start_holder
  start_pull_request_job
  mkdir -p "$GRM_STATE_DIR/history.log"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  ! has_record holding "$holder"
  [ "$(wc -l < "$GRM_STATE_DIR/history.missed")" -eq 1 ]
}

@test "a cut-back that fails keeps the whole log" {
  start_holder
  start_pull_request_job
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/tail"
  chmod +x "$BATS_TEST_TMPDIR/bin/tail"
  printf '%s\n' 1 2 3 4 > "$GRM_STATE_DIR/history.log"
  GRM_HISTORY_MAX=2 PATH="$BATS_TEST_TMPDIR/bin:$PATH" "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  [ "$(wc -l < "$GRM_STATE_DIR/history.log")" -eq 5 ]
  [ -z "$(find "$GRM_STATE_DIR" -maxdepth 1 -name 'history.log.*')" ]
}
