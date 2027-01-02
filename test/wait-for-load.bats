#!/usr/bin/env bats
load helpers

fake_load() {
  export GRM_PROC="$BATS_TEST_TMPDIR/proc"
  mkdir -p "$GRM_PROC"
  printf '%s 0 0 1/1 1\n' "$1" > "$GRM_PROC/loadavg"
  printf 'MemAvailable: %s kB\n' "$2" > "$GRM_PROC/meminfo"
}

@test "load wait passes immediately under both limits" {
  fake_load 0.5 4194304
  run "$GRM_ROOT/bin/wait-for-load" --max-load 1 --min-mem-mb 1024 --interval 0
  [ "$status" -eq 0 ]
}

@test "load wait observes changing files" {
  fake_load 8 0
  (sleep 0.15; printf '0.5 0 0\n' > "$GRM_PROC/loadavg"; printf 'MemAvailable: 4194304 kB\n' > "$GRM_PROC/meminfo") &
  processes+=("$!")
  run "$GRM_ROOT/bin/wait-for-load" --max-load 1 --min-mem-mb 1024 --timeout 3 --interval 0.02
  [ "$status" -eq 0 ]
  [[ $output != *'::warning::'* ]]
}

@test "timeout can proceed with warning or fail" {
  fake_load 1 4194304
  run "$GRM_ROOT/bin/wait-for-load" --max-load 1 --timeout 0 --interval 0
  [ "$status" -eq 0 ]
  [[ $output == *'::warning::'* ]]
  fake_load 0 0
  run "$GRM_ROOT/bin/wait-for-load" --timeout 0 --on-timeout fail --interval 0
  [ "$status" -eq 1 ]
}

@test "missing metrics do not count as an idle machine" {
  export GRM_PROC="$BATS_TEST_TMPDIR/missing"
  run "$GRM_ROOT/bin/wait-for-load" --timeout 0 --on-timeout fail
  [ "$status" -eq 1 ]
  run "$GRM_ROOT/bin/wait-for-load" --min-mem-mb invalid
  [ "$status" -eq 2 ]
}

@test "only a wait that happened is noted in the job's record, also when it times out" {
  sleep 300 3>&- &
  holder=$!
  processes+=("$holder")
  "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  export GRM_SLOTS_HOLDER=$holder
  fake_load 0.5 4194304
  "$GRM_ROOT/bin/wait-for-load" --max-load 1
  ! grep -q ' load ' "$GRM_STATE_DIR/jobs/$holder"
  "$GRM_ROOT/bin/wait-for-load" --max-load 0 --timeout 0 --interval 0
  ! grep -q ' load ' "$GRM_STATE_DIR/jobs/$holder"
  "$GRM_ROOT/bin/wait-for-load" --max-load 0 --timeout 1 --interval 0.1
  [ "$(awk '$2 == "load" {print $1}' "$GRM_STATE_DIR/jobs/$holder" | xargs)" = 'waiting waited' ]
}

@test "a cancelled wait ends in the job's record, and the signal still ends the program" {
  sleep 300 3>&- &
  holder=$!
  processes+=("$holder")
  "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  export GRM_SLOTS_HOLDER=$holder
  "$GRM_ROOT/bin/wait-for-load" --max-load 0 --interval 30 3>&- &
  waiter=$!
  processes+=("$waiter")
  wait_for grep -q '^waiting load' "$GRM_STATE_DIR/jobs/$holder"
  wait_for pgrep -P "$waiter" sleep
  SECONDS=0 result=0
  kill -TERM "$waiter"
  wait "$waiter" || result=$?
  [ "$result" -eq 143 ]
  ((SECONDS <= 5))
  grep -q '^waited load' "$GRM_STATE_DIR/jobs/$holder"
}

@test "a wait whose step is gone is not closed: what ran meanwhile is unknown" {
  sleep 300 3>&- &
  holder=$!
  processes+=("$holder")
  "$GRM_ROOT/hooks/job-started.sh" --holder "$holder"
  fake_load 8 4194304
  GRM_SLOTS_HOLDER=$holder bash -c '"$1/bin/wait-for-load" --max-load 1 --interval 0.05 & echo $! > "$2"; sleep 300' \
    _ "$GRM_ROOT" "$BATS_TEST_TMPDIR/waiter" > /dev/null 2>&1 3>&- &
  step=$!
  processes+=("$step")
  wait_for grep -q '^waiting load' "$GRM_STATE_DIR/jobs/$holder"
  kill -KILL "$step"
  wait "$step" || true
  waiter=$(< "$BATS_TEST_TMPDIR/waiter")
  printf '0.5 0 0 1/1 1\n' > "$GRM_PROC/loadavg"
  waiter_is_gone() { ! kill -0 "$waiter" 2>/dev/null; }
  wait_for waiter_is_gone
  ! grep -q '^waited load' "$GRM_STATE_DIR/jobs/$holder"
}
