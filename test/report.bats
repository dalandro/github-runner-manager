#!/usr/bin/env bats
load helpers

# One history line: days ago, repository, job, working, waited, slots, slots
# again, device, load, units, CPU seconds and workflow.
add_run() {
  printf '%s %s %s 1001 1 push main %s %s %s %s %s %s %s %s - %s\n' \
    "$(($(date +%s) - $1 * 86400))" "${@:2}" >> "$GRM_STATE_DIR/history.log"
}

setup_history() {
  mkdir -p "$GRM_STATE_DIR"
  : > "$GRM_STATE_DIR/history.lock"
  mkdir -p "$BATS_TEST_TMPDIR/stubs"
  printf '#!/bin/sh\necho 8\n' > "$BATS_TEST_TMPDIR/stubs/getconf"
  chmod +x "$BATS_TEST_TMPDIR/stubs/getconf"
  export PATH="$BATS_TEST_TMPDIR/stubs:$PATH"
  add_run 1 org/repo-a build 600 0 0 0 0 0 2 1800 'CI checks'
  add_run 2 org/repo-a build 300 1000 900 60 120 30 2 900 'CI checks'
  add_run 3 org/repo-a build 420 0 0 0 0 0 2 1260 'CI checks'
  add_run 1 org/repo-a lint 30 5 5 0 0 0 2 15 'CI checks'
  add_run 1 org/repo-a lint 50 0 0 0 0 0 2 25 'CI checks'
  add_run 2 org/repo-a lint 40 0 0 0 0 0 2 20 'CI checks'
  add_run 1 org/repo-b test 3900 0 0 0 0 0 1 - CI
  add_run 40 org/repo-b old 9999 0 0 0 0 0 1 - CI
}

@test "the report ranks jobs by working time and leaves the waits out" {
  setup_history
  run "$GRM_ROOT/bin/grm-report"
  [ "$status" -eq 0 ]
  [ "$(grep ' org/' <<< "$output" | grep -v holds)" = "$(cat <<'ROWS'
   1h 05m     1    1h 05m    1h 05m      1      -  org/repo-b test (CI)
  22m 00s     3    7m 00s   10m 00s      2    3.0  org/repo-a build (CI checks)
   2m 00s     3       40s       50s      2    0.5  org/repo-a lint (CI checks)
ROWS
)" ]
  [[ $output != *WAITED* ]]
}

@test "the report names jobs whose units do not fit their cores" {
  setup_history
  run "$GRM_ROOT/bin/grm-report"
  [ "$(grep holds <<< "$output")" = '  org/repo-a lint (CI checks): holds 2, its 0.5 cores on average fit 1' ]
}

@test "waits, a longer period and one repository can be asked for" {
  setup_history
  run "$GRM_ROOT/bin/grm-report" --waits
  grep -Fx '  16m 40s   15m 00s      1m 00s    2m 00s       30s  org/repo-a build (CI checks)' <<< "$output"
  grep -Fx '       5s        5s          0s        0s        0s  org/repo-a lint (CI checks)' <<< "$output"
  run "$GRM_ROOT/bin/grm-report" --days 50 --repo repo-b
  [[ $output == *'org/repo-b old (CI)'* && $output != *repo-a* ]]
  run "$GRM_ROOT/bin/grm-report" --repo org/repo-a
  [[ $output == *'org/repo-a build'* && $output != *repo-b* ]]
}

@test "the median of an even number of runs, the newest units and the rounding of cores" {
  setup_history
  : > "$GRM_STATE_DIR/history.log"
  # 1.2 units of cores fit 1; 1.5 fit 2.
  add_run 1 org/repo-a even 100 0 0 0 0 0 1 240 CI
  add_run 2 org/repo-a even 31 0 0 0 0 0 3 74 CI
  add_run 3 org/repo-a even 20 0 0 0 0 0 3 48 CI
  add_run 4 org/repo-a even 10 0 0 0 0 0 3 24 CI
  for day in 1 2 3; do add_run "$day" org/repo-a half 100 0 0 0 0 0 1 300 CI; done
  for day in 1 2; do add_run "$day" org/repo-a twice 100 0 0 0 0 0 4 10 CI; done
  run "$GRM_ROOT/bin/grm-report"
  grep -Fx '   2m 41s     4       25s    1m 40s      1    2.4  org/repo-a even (CI)' <<< "$output"
  [ "$(grep holds <<< "$output")" = '  org/repo-a half (CI): holds 1, its 3.0 cores on average fit 2' ]
}

@test "lines that cannot be used are left out and counted, and no history is not an error" {
  run "$GRM_ROOT/bin/grm-report"
  [ "$status" -eq 0 ]
  [ "$output" = 'No finished jobs in the history of the last 30 day(s).' ]
  setup_history
  run "$GRM_ROOT/bin/grm-report"
  [[ $output != *'Left out'* ]]
  add_run 1 org/repo-c odd 5 a a 0 0 0 1 - CI
  add_run 1 org/repo-c negative 5 -1 -1 0 0 0 1 - CI
  add_run 1 org/repo-c unknown - - 0 0 0 0 1 - CI
  add_run 40 org/repo-c old - - 0 0 0 0 1 - CI
  echo junk >> "$GRM_STATE_DIR/history.log"
  printf '%s\n' "$(date +%s)" "$(date +%s)" 1000 > "$GRM_STATE_DIR/history.missed"
  run "$GRM_ROOT/bin/grm-report"
  [ "$status" -eq 0 ]
  grep -Fx 'Left out: 4 line(s) without a usable time, 2 finished job(s) that could not be written.' <<< "$output"
  [[ $output != *repo-c* && $output != *junk* ]]
  run "$GRM_ROOT/bin/grm-report" --repo repo-b
  [[ $output == *'Left out: 1 line(s)'* ]]
  : > "$GRM_STATE_DIR/history.log"
  add_run 1 org/repo-c unknown - - 0 0 0 0 1 - CI
  run "$GRM_ROOT/bin/grm-report"
  [[ $output == 'No finished jobs'*'Left out: 1 line(s)'* ]]
}

@test "a job that finishes during a report keeps its history line" {
  setup_history
  mkfifo "$BATS_TEST_TMPDIR/go"
  printf '#!/bin/sh\n: > "%s/parsing"\nread -r _ < "%s/go"\nexec %s "$@"\n' \
    "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" "$(command -v awk)" > "$BATS_TEST_TMPDIR/stubs/awk"
  chmod +x "$BATS_TEST_TMPDIR/stubs/awk"
  "$GRM_ROOT/bin/grm-report" > /dev/null 2>&1 3>&- &
  report=$!
  processes+=("$report")
  wait_for test -e "$BATS_TEST_TMPDIR/parsing"
  rm "$BATS_TEST_TMPDIR/stubs/awk"
  start_holder
  GITHUB_REPOSITORY=org/repo-a GITHUB_JOB=late GITHUB_WORKFLOW=CI "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  "$GRM_ROOT/hooks/job-completed.sh" --holder "$holder"
  grep -q ' org/repo-a late ' "$GRM_STATE_DIR/history.log"
  echo > "$BATS_TEST_TMPDIR/go"
  wait "$report"
}

@test "control characters in the log do not reach the terminal" {
  setup_history
  add_run 1 org/repo-a esc 700 0 0 0 0 0 1 - $'C\e[31mI\302\233x\ty'
  run "$GRM_ROOT/bin/grm-report"
  [[ $output == *'org/repo-a esc (C?[31mI?x?y)'* ]]
}

@test "the report rejects unknown or bad arguments" {
  for arguments in '--days 0' '--days x' '--days' '--what'; do
    # shellcheck disable=SC2086 # split into arguments
    run "$GRM_ROOT/bin/grm-report" $arguments
    [ "$status" -eq 2 ]
  done
}
