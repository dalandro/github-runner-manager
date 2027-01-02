#!/usr/bin/env bats
load helpers

# One history line: days ago, repository, job, working, slots, slots again,
# device, load, units, CPU seconds and workflow.
add_run() {
  printf '%s %s %s 1001 1 push main %s %s %s %s %s %s %s - %s\n' \
    "$(($(date +%s) - $1 * 86400))" "${@:2}" >> "$GRM_STATE_DIR/history.log"
}

setup_history() {
  mkdir -p "$GRM_STATE_DIR"
  : > "$GRM_STATE_DIR/history.lock"
  mkdir -p "$BATS_TEST_TMPDIR/stubs"
  printf '#!/bin/sh\necho 8\n' > "$BATS_TEST_TMPDIR/stubs/getconf"
  chmod +x "$BATS_TEST_TMPDIR/stubs/getconf"
  export PATH="$BATS_TEST_TMPDIR/stubs:$PATH"
  add_run 1 org/repo-a build 600 0 0 0 0 2 1800 'CI checks'
  add_run 2 org/repo-a build 300 900 60 120 30 2 900 'CI checks'
  add_run 3 org/repo-a build 420 0 0 0 0 2 1260 'CI checks'
  add_run 1 org/repo-a lint 30 5 0 0 0 2 15 'CI checks'
  add_run 1 org/repo-a lint 50 0 0 0 0 2 25 'CI checks'
  add_run 2 org/repo-a lint 40 0 0 0 0 2 20 'CI checks'
  add_run 1 org/repo-b test 3900 0 0 0 0 1 - CI
  add_run 40 org/repo-b old 9999 0 0 0 0 1 - CI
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
  grep -Fx '  18m 30s   15m 00s      1m 00s    2m 00s       30s  org/repo-a build (CI checks)' <<< "$output"
  grep -Fx '       5s        5s          0s        0s        0s  org/repo-a lint (CI checks)' <<< "$output"
  run "$GRM_ROOT/bin/grm-report" --days 50 --repo repo-b
  [[ $output == *'org/repo-b old (CI)'* && $output != *repo-a* ]]
  run "$GRM_ROOT/bin/grm-report" --repo org/repo-a
  [[ $output == *'org/repo-a build'* && $output != *repo-b* ]]
}

@test "damaged history lines are skipped, and no history is not an error" {
  run "$GRM_ROOT/bin/grm-report"
  [ "$status" -eq 0 ]
  [ "$output" = 'No finished jobs in the history of the last 30 day(s).' ]
  setup_history
  printf 'junk\n%s org/repo-c x 1 1 push main 5 a 0 0 0 1 - - CI\n' "$(date +%s)" >> "$GRM_STATE_DIR/history.log"
  run "$GRM_ROOT/bin/grm-report"
  [ "$status" -eq 0 ]
  [[ $output != *repo-c* && $output != *junk* ]]
}

@test "the report rejects unknown or bad arguments" {
  for arguments in '--days 0' '--days x' '--days' '--what'; do
    # shellcheck disable=SC2086 # split into arguments
    run "$GRM_ROOT/bin/grm-report" $arguments
    [ "$status" -eq 2 ]
  done
}
