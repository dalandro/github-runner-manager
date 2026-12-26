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
holder=$(find_worker_pid)
if [[ ${1:-} == --holder && $# == 2 ]]; then
  holder=$2
elif (($#)); then
  usage_error 'usage: job-completed.sh [--holder PID]'
fi
[[ -n $holder ]] || usage_error 'job-completed.sh must run as a runner job hook; use --holder for manual use'
record_duration "$holder"
remove_job_record "$holder"
prune_flyctl_cache 2>/dev/null || true
exec "$GRM_ROOT/bin/job-slots" release --holder "$holder"
