#!/usr/bin/env bats
load helpers

# A stand-in docker that reports how it was called, after the wrapper on PATH,
# and a program with the job worker's name to call it from, as the runner does.
setup_docker() {
  id=$(printf 'a%.0s' {1..64})
  mkdir -p "$BATS_TEST_TMPDIR/real"
  cat > "$BATS_TEST_TMPDIR/real/docker" <<'SCRIPT'
#!/usr/bin/env bash
printf 'pid %s\n' "$$"
printf 'arg <%s>\n' "$@"
if [[ ${1:-} == read ]]; then cat; fi
if [[ ${1:-} == wait ]]; then trap 'echo got TERM; exit 9' TERM; echo ready; while :; do sleep 0.05; done; fi
exit "${DOCKER_EXIT:-0}"
SCRIPT
  chmod +x "$BATS_TEST_TMPDIR/real/docker"
  cp "$(command -v bash)" "$BATS_TEST_TMPDIR/Runner.Worker"
  system_path=$PATH
  export PATH="$GRM_ROOT/runner-path:$BATS_TEST_TMPDIR/real:$PATH"
}

# Runs docker with the arguments as a child of the worker. The second command
# keeps bash from replacing itself with docker.
worker_docker() { "$BATS_TEST_TMPDIR/Runner.Worker" -c 'docker "$@"; exit $?' _ "$@"; }

arguments() { grep '^arg' <<< "$output"; }

@test "the worker's removal of a container also removes its anonymous volumes" {
  setup_docker
  run worker_docker rm --force "$id"
  [ "$status" -eq 0 ]
  [ "$(arguments)" = "$(printf 'arg <%s>\n' rm --force --volumes "$id")" ]
  DOCKER_EXIT=3 run worker_docker rm --force "$id"
  [ "$status" -eq 3 ]
}

@test "the same removal by a job step is passed on as it is" {
  setup_docker
  run docker rm --force "$id"
  [ "$(arguments)" = "$(printf 'arg <%s>\n' rm --force "$id")" ]
}

@test "any other call by the worker is passed on as it is" {
  setup_docker
  local call
  for call in "rm $id" "rm -f $id" "rm --force postgres" "rm --force $id $id" "rm --force --volumes $id" \
    "stop --force $id" "volume rm --force $id" "network rm $id"; do
    # shellcheck disable=SC2086 # split into arguments
    run worker_docker $call
    # shellcheck disable=SC2086
    [ "$(arguments)" = "$(printf 'arg <%s>\n' $call)" ]
  done
  run worker_docker run --label 'two words' '' '*' $'new\nline'
  [ "$(grep -v '^pid' <<< "$output")" = "$(printf 'arg <%s>\n' run --label 'two words' '' '*' $'new\nline')" ]
}

@test "stdin, exit code, process id and signals are docker's own" {
  setup_docker
  DOCKER_EXIT=42 run docker read <<< 'from stdin'
  [ "$status" -eq 42 ]
  [[ $output == *'from stdin'* ]]
  docker wait > "$BATS_TEST_TMPDIR/out" 3>&- &
  local process=$!
  processes+=("$process")
  wait_for grep -q ready "$BATS_TEST_TMPDIR/out"
  grep -qx "pid $process" "$BATS_TEST_TMPDIR/out"
  kill -TERM "$process"
  local result=0
  wait "$process" || result=$?
  [ "$result" -eq 9 ]
  grep -qx 'got TERM' "$BATS_TEST_TMPDIR/out"
}

@test "the wrapper never finds itself: not twice on PATH, by link, or from another checkout" {
  setup_docker
  mkdir -p "$BATS_TEST_TMPDIR/other/runner-path" "$BATS_TEST_TMPDIR/links"
  cp "$GRM_ROOT/runner-path/docker" "$BATS_TEST_TMPDIR/other/runner-path/docker"
  ln -s "$GRM_ROOT/runner-path/docker" "$BATS_TEST_TMPDIR/links/docker"
  PATH="$BATS_TEST_TMPDIR/links:$BATS_TEST_TMPDIR/other/runner-path:$GRM_ROOT/runner-path:$PATH" \
    run timeout 10 docker version
  [ "$status" -eq 0 ]
  [ "$(arguments)" = 'arg <version>' ]
}

@test "the wrapper never finds itself through copies or without readlink" {
  setup_docker
  local copies=$BATS_TEST_TMPDIR/copies result=0 message
  mkdir -p "$copies/one" "$copies/two" "$BATS_TEST_TMPDIR/tools"
  cp "$GRM_ROOT/runner-path/docker" "$copies/one/docker"
  # One file under two names, as a bind mount makes it.
  ln "$copies/one/docker" "$copies/two/docker"
  cp "$GRM_ROOT/runner-path/docker" "$BATS_TEST_TMPDIR/tools/docker"
  PATH="$copies/one:$copies/two:$BATS_TEST_TMPDIR/tools:$PATH" run timeout 10 docker version
  [ "$status" -eq 0 ]
  [ "$(arguments)" = 'arg <version>' ]
  ln -s "$(PATH=$system_path command -v bash)" "$BATS_TEST_TMPDIR/tools/"
  message=$(PATH="$GRM_ROOT/runner-path:$copies/one:$copies/two:$BATS_TEST_TMPDIR/tools" "$(PATH=$system_path command -v timeout)" 10 docker version 2>&1) || result=$?
  [ "$result" -eq 127 ]
  [ "$message" = 'docker: command not found' ]
}

@test "a step's shell settings do not reach docker's output" {
  setup_docker
  echo 'echo from BASH_ENV' > "$BATS_TEST_TMPDIR/settings"
  # The stand-in is a bash script too, so it must not read them either.
  sed -i '1s/.*/#!\/bin\/bash -p/' "$BATS_TEST_TMPDIR/real/docker"
  run env "BASH_ENV=$BATS_TEST_TMPDIR/settings" SHELLOPTS=xtrace "$GRM_ROOT/runner-path/docker" version
  [ "$status" -eq 0 ]
  [ "$(grep -v '^pid' <<< "$output")" = 'arg <version>' ]
}

@test "without docker the wrapper fails like a missing command" {
  setup_docker
  mkdir -p "$BATS_TEST_TMPDIR/tools"
  ln -s "$(PATH=$system_path command -v bash)" "$BATS_TEST_TMPDIR/tools/"
  local message result=0
  message=$(PATH="$GRM_ROOT/runner-path:$BATS_TEST_TMPDIR/tools" "$(PATH=$system_path command -v timeout)" 10 docker version 2>&1) || result=$?
  [ "$result" -eq 127 ]
  [ "$message" = 'docker: command not found' ]
}
