#!/usr/bin/env bash
# Shared configuration and Linux process identity. Bash 4.4+.
# Precedence: exported environment > sourced config > defaults.
# GRM_RUNNERS is a Bash array in the config (arrays cannot be exported).
# Test seams GRM_PROC (loadavg, meminfo, osrelease and a process's cgroup) and
# GRM_CGROUP; identities always use /proc.

GRM_ROOT=$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")

load_config() {
  local name index
  local -a names=() values=()
  while IFS= read -r name; do
    [[ $name == GRM_* ]] || continue
    names+=("$name")
    values+=("${!name}")
  done < <(compgen -e)
  GRM_CONFIG=${GRM_CONFIG:-$GRM_ROOT/config.env}
  if [[ -f $GRM_CONFIG ]]; then
    # shellcheck source=/dev/null
    source "$GRM_CONFIG"
  fi
  for index in "${!names[@]}"; do
    printf -v "${names[index]}" '%s' "${values[index]}"
    export "${names[index]}"
  done
  GRM_CONFIG=$(readlink -m "$GRM_CONFIG")
  : "${GRM_RUNNERS_DIR:=$HOME/runners}"
  : "${GRM_DISK_PATH:=}" "${GRM_MIN_DISK_MB:=30720}"
  # Empty is a choice here: no Windows drive to read.
  GRM_WINDOWS_DRIVE=${GRM_WINDOWS_DRIVE-/mnt/c}
  if ! declare -p GRM_RUNNERS &>/dev/null; then GRM_RUNNERS=(); fi
  : "${GRM_STATE_DIR:=${XDG_STATE_HOME:-$HOME/.local/state}/github-runner-manager}"
  : "${GRM_SLOTS_CAPACITY:=6}" "${GRM_SLOTS_MAX_WAIT:=2700}" "${GRM_SLOTS_POLL:=1}"
  : "${GRM_DEVICE_LOCK:=$GRM_STATE_DIR/device.lock}"
  : "${GRM_DEVICE_LOCK_TIMEOUT:=3600}" "${GRM_DEVICE_LOCK_GRACE:=5}"
  : "${GRM_DEVICE_LOCK_PARK:=1}"
  : "${GRM_MAX_LOAD:=$(getconf _NPROCESSORS_ONLN)}"
  : "${GRM_MIN_MEM_MB:=3072}" "${GRM_LOAD_TIMEOUT:=1800}"
  : "${GRM_WATCHDOG_MIN_AGE:=600}" "${GRM_WATCHDOG_KILL:=0}"
  : "${GRM_WATCHDOG_KILL_ALLOW:=}" "${GRM_UNIT_PREFIX:=grm-runner-}"
  : "${GRM_SYSTEMD_USER_DIR:=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
  : "${GRM_SYSTEMCTL:=systemctl --user}" "${GRM_PROC:=/proc}"
  : "${GRM_CGROUP:=/sys/fs/cgroup}"
  : "${GRM_EVENTS_MAX:=500}" "${GRM_DURATIONS_MAX:=1000}" "${GRM_HISTORY_MAX:=100000}"
  : "${GRM_RUNNER_LOG_DAYS:=14}"
  : "${GRM_UMASK:=077}" "${GRM_LOCK_WAIT:=30}"
  : "${GRM_RELAY_URL:=}" "${GRM_RELAY_SHARE_DETAILS:=0}"
  : "${GRM_RELAY_TOKEN_FILE:=${XDG_CONFIG_HOME:-$HOME/.config}/grm/relay-token}"
  if ! declare -p GRM_JOB_WEIGHTS &>/dev/null; then GRM_JOB_WEIGHTS=(); fi
}
load_config

get_start_time() {
  local stat
  local -a fields
  [[ $1 =~ ^[0-9]+$ ]] || return 0
  { IFS= read -r stat < "/proc/$1/stat"; } 2>/dev/null || return 0
  read -r -a fields <<< "${stat##*) }"
  [[ ${fields[0]:-Z} != Z && ${fields[0]:-X} != X ]] || return 0
  printf '%s\n' "${fields[19]:-}"
}

is_alive() {
  [[ -n $2 && $(get_start_time "$1") == "$2" ]]
}

# Report current-user flock holders without opening or taking the lock.
find_lock_holders() {
  local lock=$1 directory descriptor number
  for directory in /proc/[0-9]*; do
    [[ -O $directory ]] || continue
    for descriptor in "$directory"/fd/*; do
      [[ $descriptor -ef $lock ]] || continue
      number=${descriptor##*/}
      # fdinfo follows the open file description after the flock process exits.
      awk '$1 == "lock:" && /FLOCK/ {found=1} END {exit !found}' "$directory/fdinfo/$number" 2>/dev/null || continue
      printf '%s %s\n' "${directory##*/}" "$number"
    done
  done
}

# Test seam: GRM_WORKER_COMM renames the worker process to look for, so tests
# that run inside a real Actions job do not find the job's own worker.
find_worker_pid() {
  local process=$$ comm stat
  local -a fields
  while [[ $process =~ ^[0-9]+$ ]] && ((process > 1)); do
    { IFS= read -r comm < "/proc/$process/comm"; } 2>/dev/null || break
    if [[ $comm == "${GRM_WORKER_COMM:-Runner.Worker}" ]]; then printf '%s\n' "$process"; return; fi
    { IFS= read -r stat < "/proc/$process/stat"; } 2>/dev/null || break
    read -r -a fields <<< "${stat##*) }"
    process=${fields[1]:-0}
  done
  return 0
}

# Report flock holders other than the legitimate wrapper once their process age
# reaches the minimum, one "pid fd age start comm" line each. Never signals anything.
find_stale_lock_holders() {
  local lock=$1 min_age=$2 legitimate_holder=$3 uptime ticks process number start age comm
  read -r uptime _ < /proc/uptime
  ticks=$(getconf CLK_TCK)
  while read -r process number; do
    [[ $process != "$legitimate_holder" ]] || continue
    start=$(get_start_time "$process")
    [[ -n $start ]] || continue
    age=$(awk -v uptime="$uptime" -v start="$start" -v ticks="$ticks" 'BEGIN {printf "%.0f", int(uptime - start / ticks)}')
    ((age >= min_age)) || continue
    { IFS= read -r comm < "/proc/$process/comm"; } 2>/dev/null || continue
    printf '%s %s %s %s %s\n' "$process" "$number" "$age" "$start" "$comm"
  done < <(find_lock_holders "$lock")
}

# Append "epoch kind subject detail" to the bounded event log read by the status
# views (docs/events.md).
log_event() {
  local kind=$1 subject=${2:-unknown} detail=${3:-}
  subject=${subject//[[:space:]]/_}
  detail=${detail//[[:cntrl:]]/ }
  append_log_line events "$GRM_EVENTS_MAX" "$kind ${subject:-unknown} $detail"
}

# Append "epoch line" to $GRM_STATE_DIR/<name>.log, kept to the newest <max>
# lines once it passes twice that; a max of 0 turns the log off. Best effort:
# logging never fails a gate or hook, and a line is dropped when the log stays
# locked for a second, so a stuck reader cannot stall one.
append_log_line() { write_log_line "$@" 2>/dev/null || true; }

# The same, but fails when the line was not written. The cut-back is written
# aside under <name>.lock and renamed over the log, so that one cut short
# leaves the whole log, and a reader keeps the file it opened.
write_log_line() {
  local name=$1 max=$2 line=$3 log=$GRM_STATE_DIR/$1.log log_lock_fd count
  if ! is_uint "$max" || ((max == 0)); then return 0; fi
  # Each step is checked: errexit does not apply in a subshell tested by ||.
  (
    mkdir -p "$GRM_STATE_DIR" && exec {log_lock_fd}<>"$GRM_STATE_DIR/$name.lock" || exit 1
    flock -w 1 "$log_lock_fd" || exit 1
    # Never write through a symlink or into anything but a plain file.
    [[ ! -L $log && (! -e $log || -f $log) ]] || exit 1
    printf '%s %s\n' "$(date +%s)" "$line" >> "$log" || exit 1
    count=$(wc -l < "$log")
    if ((count > max * 2)); then
      temporary=$(mktemp "$log.XXXXXX") || exit 0
      if ! { chmod "$GRM_FILE_MODE" "$temporary" && tail -n "$max" "$log" > "$temporary" && mv -fT "$temporary" "$log"; }; then
        rm -f "$temporary"
      fi
    fi
  )
}

# Job records: what a runner job hook knows about its job, for the status views
# (docs/job-slots.md#job-records). One file per holder, jobs/<pid>, with one
# "key value" line per known field; the first line, "start <ticks>", ties it to
# that process so a reused pid never inherits a record. Best effort, like the
# event log: a record that cannot be written never fails the hook.
write_job_record() {
  local holder=$1 start directory=$GRM_STATE_DIR/jobs temporary=''
  is_uint "$holder" || return 0
  start=$(get_start_time "$holder")
  [[ -n $start ]] || return 0
  # Each step is checked: errexit does not apply in a subshell tested by ||.
  (
    { mkdir -p "$directory" && [[ ! -L $directory ]]; } || exit 0
    reap_job_records "$directory"
    temporary=$(mktemp "$directory/.record.XXXXXX") || exit 0
    if chmod "$GRM_FILE_MODE" "$temporary" && {
      printf 'start %s\nqueued_at %s\narrived %s\n' "$start" "$(date +%s)" "$(get_uptime)"
      job_record_line repository "${GITHUB_REPOSITORY:-}"
      job_record_line workflow "${GITHUB_WORKFLOW:-}"
      job_record_line job "${GITHUB_JOB:-}"
      job_record_line run_id "${GITHUB_RUN_ID:-}"
      job_record_line run_attempt "${GITHUB_RUN_ATTEMPT:-}"
      job_record_line ref "${GITHUB_REF:-}"
      job_record_line head_ref "${GITHUB_HEAD_REF:-}"
      job_record_line sha "${GITHUB_SHA:-}"
      job_record_line event "${GITHUB_EVENT_NAME:-}"
      job_record_line actor "${GITHUB_ACTOR:-}"
      job_record_line runner "${RUNNER_NAME:-}"
      job_record_line server_url "${GITHUB_SERVER_URL:-}"
      get_pull_request "${GITHUB_EVENT_PATH:-}"
    } > "$temporary" &&
      # Renamed over (GNU -T: never into a directory), so a symlink at the
      # record path is replaced, never written through.
      mv -fT "$temporary" "$directory/$holder"; then
      exit 0
    fi
    rm -f "$temporary"
  ) 2>/dev/null || true
}

# A field on one line, without control characters, at most 256 characters; an
# empty value is left out.
job_record_line() {
  local value=${2//[[:cntrl:]]/ }
  [[ -n $value ]] || return 0
  printf '%s %s\n' "$1" "${value:0:256}"
}

# The pull request number and title as job record lines, from the event
# payload the runner gives every job. Needs python3; without it, or for an
# event that is not about a pull request, prints nothing.
get_pull_request() {
  local payload=$1 number title
  [[ -n $payload && -r $payload ]] && command -v python3 > /dev/null || return 0
  { IFS= read -r number && IFS= read -r -d '' title; } < <(timeout 5 python3 -I -c '
import json, sys
pull = json.load(open(sys.argv[1])).get("pull_request") or {}
number, title = pull.get("number"), pull.get("title")
if type(number) is int and isinstance(title, str):
    sys.stdout.write("%d\n%s" % (number, title))
' "$payload" 2>/dev/null) || true
  is_uint "${number:-}" || return 0
  job_record_line pull_request "$number"
  job_record_line pull_request_title "$title"
}

# Drops the records of jobs whose process is gone: a completion hook that never
# ran (runner killed, host rebooted) leaves one behind. So does a hook killed
# mid-write: its temporary file goes once it is a minute old.
reap_job_records() {
  local file key start
  find "$1" -maxdepth 1 -type f -name '.record.*' -mmin +1 -delete 2>/dev/null || true
  for file in "$1"/[0-9]*; do
    is_uint "${file##*/}" && [[ -f $file && ! -L $file ]] || continue
    key='' start=''
    { read -r key start < "$file"; } 2>/dev/null || true
    if [[ $key != start ]] || ! is_alive "${file##*/}" "$start"; then rm -f "$file"; fi
  done
}

# Appends "epoch seconds repository job workflow" to the duration log, the
# status views' estimates (docs/job-slots.md#run-durations): how long the job
# whose record this is has been on the host, from its start hook to now. Only
# a whole record of this very process counts; nothing else is logged.
record_duration() {
  local holder=$1 file=$GRM_STATE_DIR/jobs/$1 start line key value now
  local -a lines=()
  local -A fields=()
  is_uint "$holder" && [[ ! -L $GRM_STATE_DIR/jobs && -f $file && ! -L $file ]] || return 0
  start=$(get_start_time "$holder")
  mapfile -t -n 32 lines < <(head -c 16384 "$file" 2>/dev/null) || return 0
  [[ -n $start && ${lines[0]:-} == "start $start" ]] || return 0
  for line in "${lines[@]:1}"; do
    read -r key value <<< "$line" || true
    case $key in queued_at|repository|workflow|job) fields[$key]=$value;; esac
  done
  now=$(date +%s)
  # An epoch is too long for is_uint; twelve digits last for millennia.
  [[ ${fields[queued_at]:-} =~ ^[1-9][0-9]{0,11}$ ]] && ((fields[queued_at] <= now)) || return 0
  [[ -n ${fields[repository]:-} && -n ${fields[job]:-} && -n ${fields[workflow]:-} ]] || return 0
  append_log_line durations "$GRM_DURATIONS_MAX" \
    "$((now - fields[queued_at])) ${fields[repository]//[[:space:]]/_} ${fields[job]//[[:space:]]/_} ${fields[workflow]}"
}

# Adds lines to a job's record: what the gates learn about the job while it
# runs. Best effort; a holder without a record gets none.
note_job() {
  local holder=$1 file=$GRM_STATE_DIR/jobs/$1 key='' start=''
  shift
  is_uint "$holder" && [[ ! -L $GRM_STATE_DIR/jobs && -f $file && ! -L $file ]] || return 0
  { read -r key start < "$file"; } 2>/dev/null || true
  [[ $key == start ]] && is_alive "$holder" "$start" || return 0
  { printf '%s\n' "$@" >> "$file"; } 2>/dev/null || true
}

# CPU microseconds used so far by the runner unit a process belongs to, whose
# jobs run one at a time. Nothing outside such a unit: other work would count.
get_unit_cpu() {
  local path
  path=$(sed -n 's/^0:://p' "$GRM_PROC/$1/cgroup" 2>/dev/null) || return 0
  [[ ${path##*/} == "$GRM_UNIT_PREFIX"*.service ]] || return 0
  awk '$1 == "usage_usec" {print $2}' "$GRM_CGROUP$path/cpu.stat" 2>/dev/null || true
}

# Seconds since boot. Durations in the history use it: the wall clock can step.
get_uptime() {
  local uptime
  read -r uptime _ < /proc/uptime
  printf '%s\n' "${uptime%.*}"
}

# A gate that makes job $1 wait for $2 (device, unpark or load) notes when it
# starts and when it is over; a gate has one wait at a time. end_wait does
# nothing when none is open, so an EXIT trap can call it. A gate whose caller is
# gone leaves the wait open: the job may have gone on without it.
open_wait=''
begin_wait() {
  open_wait=$2
  note_job "$1" "waiting $2 $(get_uptime) $$"
}
end_wait() {
  local stat
  local -a fields
  [[ -n $open_wait ]] || return 0
  { IFS= read -r stat < "/proc/$$/stat"; } 2>/dev/null || return 0
  read -r -a fields <<< "${stat##*) }"
  if [[ ${fields[1]} == "$PPID" ]]; then note_job "$1" "waited $open_wait $(get_uptime) $$"; fi
  open_wait=''
}

# Appends a finished job to the history log, which bin/grm-report reads
# (docs/job-history.md has the fields). Working time is the time on the host
# during which the job waited for none of the gates, and is unknown when a wait
# never ended. Only a job that was admitted, with a whole record of this very
# process, is logged; one that should be and cannot is counted.
record_history() {
  local holder=$1 file=$GRM_STATE_DIR/jobs/$1 start line
  is_uint "$holder" && [[ ! -L $GRM_STATE_DIR/jobs && -f $file && ! -L $file ]] || return 0
  start=$(get_start_time "$holder")
  [[ -n $start ]] || return 0
  line=$(LC_ALL=C awk -v start="$start" -v now="$(get_uptime)" -v cpu_now="$(get_unit_cpu "$holder")" '
    function is_number(value) { return value ~ /^[0-9]+$/ && length(value) <= 18 }
    function word(key, value) { value = field[key]; gsub(/[ \t]/, "_", value); return value == "" ? "-" : value }
    # Of any number of waits at once, the time counts once: per kind and in all.
    function begin(kind, waiter, at) {
      if ((kind, waiter) in waiting) return
      waiting[kind, waiter]
      if (open[kind]++ == 0) since[kind] = at
      if (all_open++ == 0) all_since = at
    }
    function end(kind, waiter, at) {
      if (!((kind, waiter) in waiting)) return
      delete waiting[kind, waiter]
      if (--open[kind] == 0) wait[kind] += at - since[kind]
      if (--all_open == 0) waited += at - all_since
    }
    NR == 1 { if ($0 != "start " start) exit; whole = 1; next }
    ($1 == "waiting" || $1 == "waited") && is_number($3) {
      if ($1 == "waiting") begin($2, $4, $3); else end($2, $4, $3)
      next
    }
    !($1 in field) {
      field[$1] = substr($0, length($1) + 2)
      if ($1 == "arrived" && is_number($2)) begin("slots", "", $2)
    }
    END {
      if (!whole || !("units" in field)) exit
      if (field["repository"] == "" || field["job"] == "" || field["workflow"] == "") exit
      waited += 0
      working = now - field["arrived"] - waited
      if (!is_number(field["arrived"]) || all_open || waited < 0 || working < 0) working = waited = "-"
      cpu = "-"
      if (is_number(cpu_now) && is_number(field["cpu"]) && cpu_now - field["cpu"] >= 0)
        cpu = int((cpu_now - field["cpu"]) / 1000000 + 0.5)
      branch = field["head_ref"] != "" ? "head_ref" : "ref"
      sub(/^refs\/heads\//, "", field[branch])
      print word("repository"), word("job"), word("run_id"), word("run_attempt"), word("event"), word(branch), \
        working, waited, \
        wait["slots"] + 0, wait["unpark"] + 0, wait["device"] + 0, wait["load"] + 0, \
        word("units"), cpu, "-", field["workflow"]
    }' "$file" 2>/dev/null) || line='- - - - - - - - - - - - - - - -'
  [[ -n $line ]] || return 0
  write_log_line history "$GRM_HISTORY_MAX" "$line" 2>/dev/null ||
    { date +%s >> "$GRM_STATE_DIR/history.missed"; } 2>/dev/null || true
}

remove_job_record() {
  is_uint "$1" && [[ ! -L $GRM_STATE_DIR/jobs ]] || return 0
  rm -f "$GRM_STATE_DIR/jobs/$1" 2>/dev/null || true
}

notice() { printf '::notice::%s\n' "$*"; }
warning() { printf '::warning::%s\n' "$*" >&2; }
error() { printf '::error::%s\n' "$*" >&2; }
usage_error() { error "$*"; exit 2; }
is_uint() { [[ $1 =~ ^(0|[1-9][0-9]*)$ && ${#1} -le 9 ]]; }
is_number() { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }
# A process start time in clock ticks since boot; longer than is_uint allows.
is_ticks() { [[ $1 =~ ^(0|[1-9][0-9]{0,19})$ ]]; }

# State files name repositories, jobs and processes: by default only this
# account can read them. GRM_UMASK=007 shares them with a group, for runners
# in separate accounts (docs/runner-units.md#separate-accounts). A command
# run for a job gets the caller's umask back (GRM_CALLER_UMASK).
[[ $GRM_UMASK =~ ^0?[0-7]{3}$ ]] || usage_error "GRM_UMASK must be an octal mask such as 077, got: $GRM_UMASK"
# shellcheck disable=SC2034 # read by the scripts that source this file
GRM_CALLER_UMASK=$(umask)
umask "$GRM_UMASK"
# For files made by mktemp, which ignores the umask.
# shellcheck disable=SC2034 # read by the scripts that source this file
GRM_FILE_MODE=$(printf '%03o' $((8#666 & ~8#$GRM_UMASK)))

systemctl_user() {
  local -a systemctl_arguments
  read -r -a systemctl_arguments <<< "$GRM_SYSTEMCTL"
  "${systemctl_arguments[@]}" "$@"
}

get_load_and_memory() {
  local load available
  { read -r load _ < "$GRM_PROC/loadavg"; } 2>/dev/null || return 1
  is_number "$load" || return 1
  available=$(awk '$1 == "MemAvailable:" {print $2; exit}' "$GRM_PROC/meminfo" 2>/dev/null) || return 1
  is_uint "$available" || return 1
  printf '%s %s\n' "$load" "$((available / 1024))"
}

get_runner_units() {
  local entry name repository units extra
  [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && $GRM_UNIT_PREFIX =~ ^[a-zA-Z0-9._-]+$ ]] || usage_error 'invalid runner name or unit prefix'
  for entry in "${GRM_RUNNERS[@]}"; do
    read -r name repository units _ extra <<< "$entry"
    [[ $name == "$1" ]] || continue
    is_uint "$units" && ((units > 0)) && [[ -n $repository && -z $extra ]] || usage_error 'invalid runner configuration'
    printf '%s\n' "$units"
    return 0
  done
  usage_error "unknown runner: $1"
}

# The units for job $2 of repository $1: its GRM_JOB_WEIGHTS line, else $3, the
# runner's own. A line that cannot be used only warns, and only in that
# repository's own job logs.
get_job_units() {
  local entry repository job units extra
  # Windows line ends turn the whole list into one string.
  if [[ $(declare -p GRM_JOB_WEIGHTS 2>/dev/null) != 'declare -a'* ]]; then
    warning 'job-started: GRM_JOB_WEIGHTS is not a list, so no weights apply; check its brackets and line ends'
    printf '%s\n' "$3"
    return 0
  fi
  for entry in "${GRM_JOB_WEIGHTS[@]}"; do
    read -r repository job units extra <<< "$entry"
    [[ -n $repository && ${repository,,} == "${1,,}" ]] || continue
    if ! is_uint "$units" || ((units == 0)) || [[ -n $extra ]]; then
      warning "job-started: GRM_JOB_WEIGHTS: ignoring \"$entry\": not \"owner/repository job-id units\""
      continue
    fi
    [[ $job == "$2" ]] || continue
    if is_uint "$GRM_SLOTS_CAPACITY" && ((units > GRM_SLOTS_CAPACITY)); then
      warning "job-started: GRM_JOB_WEIGHTS: \"$entry\" is above the capacity; using $GRM_SLOTS_CAPACITY"
      units=$GRM_SLOTS_CAPACITY
    fi
    printf '%s\n' "$units"
    return 0
  done
  printf '%s\n' "$3"
}

# WorkingDirectory is a path, not a systemd quoted string.
systemd_working_directory() {
  local value=$1
  [[ $value != [[:space:]]* && $value != *[[:space:]] && $value != *$'\n'* && $value != *$'\r'* ]] || usage_error 'directory paths must not contain edge whitespace or newlines'
  printf '%s' "${value//%/%%}"
}

# A systemd quoted string; ExecStart additionally expands dollar signs.
quote_systemd() {
  local value=$1
  [[ $value != *$'\n'* && $value != *$'\r'* ]] || usage_error 'paths must not contain newlines'
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//%/%%}
  if [[ ${2:-} == exec ]]; then value=${value//\$/\$\$}; fi
  printf '"%s"' "$value"
}

render_template() {
  local template=$1 line token value
  shift
  local -a replacements=("$@")
  local index
  while IFS= read -r line || [[ -n $line ]]; do
    for ((index=0; index<${#replacements[@]}; index+=2)); do
      token=${replacements[index]} value=${replacements[index+1]}
      if [[ $line == *"$token"* ]]; then line="${line%%"$token"*}$value${line#*"$token"}"; fi
    done
    printf '%s\n' "$line"
  done < "$template"
}

write_runner_env() {
  local file=$1 mode=$2 units=${3:-} temporary
  if [[ $mode == uninstall && -f $file ]] && ! grep -Eq '^(ACTIONS_RUNNER_HOOK_JOB_STARTED|ACTIONS_RUNNER_HOOK_JOB_COMPLETED|GRM_JOB_UNITS|GRM_CONFIG)=' "$file"; then return 0; fi
  temporary=$(mktemp "$(dirname "$file")/.env.XXXXXX")
  if [[ -f $file ]]; then
    awk '!/^(ACTIONS_RUNNER_HOOK_JOB_STARTED|ACTIONS_RUNNER_HOOK_JOB_COMPLETED|GRM_JOB_UNITS|GRM_CONFIG)=/' "$file" > "$temporary"
  fi
  if [[ $mode == install ]]; then
    printf 'ACTIONS_RUNNER_HOOK_JOB_STARTED=%s/hooks/job-started.sh\nACTIONS_RUNNER_HOOK_JOB_COMPLETED=%s/hooks/job-completed.sh\nGRM_JOB_UNITS=%s\n' "$GRM_ROOT" "$GRM_ROOT" "$units" >> "$temporary"
    if [[ -f $GRM_CONFIG ]]; then printf 'GRM_CONFIG=%s\n' "$GRM_CONFIG" >> "$temporary"; fi
  fi
  chmod 600 "$temporary"
  mv -f "$temporary" "$file"
}
