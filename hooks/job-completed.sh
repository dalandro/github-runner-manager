#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/common.sh"
# setup-flyctl keeps every version it downloads in this runner's own tool cache
# and never removes one: keep the newest, drop the rest. Best effort.
prune_flyctl_cache() {
  local cache=${RUNNER_TOOL_CACHE:-}/flyctl version
  [[ -n ${RUNNER_TOOL_CACHE:-} && -d $cache && ! -L $cache ]] || return 0
  # Only real folders named like versions; anything else is left alone.
  find "$cache" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9]+(\.[0-9]+)*' -printf '%f\n' |
    sort -V | head -n -1 |
    while IFS= read -r version; do rm -rf -- "${cache:?}/$version"; done
}
# The runner logs every job in its _diag folder; delete what is older than
# GRM_RUNNER_LOG_DAYS, from this runner only. Best effort.
prune_runner_logs() {
  local worker runner age keep_minutes
  is_uint "$GRM_RUNNER_LOG_DAYS" && ((GRM_RUNNER_LOG_DAYS > 0)) || return 0
  # The worker is <runner>/bin/Runner.Worker, or under bin.<version> where an
  # update of the runner made bin a link.
  worker=$(readlink "/proc/$holder/exe") && [[ $worker == /*/*/Runner.Worker ]] || return 0
  runner=${worker%/*/*}
  [[ -d $runner/_diag ]] || return 0
  # Keep whatever was written since this job began, however long it ran.
  age=$(ps -o etimes= -p "$holder") && is_uint "${age//[[:space:]]/}" || return 0
  keep_minutes=$((GRM_RUNNER_LOG_DAYS * 1440))
  if ((keep_minutes <= age / 60)); then keep_minutes=$((age / 60 + 1)); fi
  # -type f leaves links alone, and find does not follow them (-P), nor a linked
  # _diag.
  find -P "$runner/_diag" -type f -mmin "+$keep_minutes" -delete
}
holder=$(find_worker_pid)
if [[ ${1:-} == --holder && $# == 2 ]]; then
  holder=$2
elif (($#)); then
  usage_error 'usage: job-completed.sh [--holder PID]'
fi
[[ -n $holder ]] || usage_error 'job-completed.sh must run as a runner job hook; use --holder for manual use'
record_duration "$holder"
record_history "$holder"
remove_job_record "$holder"
prune_flyctl_cache 2>/dev/null || true
prune_runner_logs 2>/dev/null || true
exec "$GRM_ROOT/bin/job-slots" release --holder "$holder"
