# Job slots

`job-slots acquire --units N --holder PID --label org/repo-a` queues a weighted
request. Hooks select the `Runner.Worker` ancestor; manual calls default to the
parent PID. `release`, `park`, and `unpark` accept `--holder PID`. Hook scripts
resolve symlinks to their installation before calling the gate.

A short flock protects `slots/state`. Updates use a temporary file and atomic
rename. No lock is held during sleep. Tickets increase monotonically; queued
requests enter in ticket order, even when a smaller request could fit first.
Repositories listed in `slots/first` in the state directory (none by default) go
ahead of the other queued jobs, in ticket order among themselves:

```bash
state=~/.local/state/github-runner-manager  # or GRM_STATE_DIR from config.env
echo org/repo-a > "$state/slots/first"      # several: separate with spaces or lines
rm "$state/slots/first"                     # back to ticket order
```

Remove the file before rolling back to a version without it, or old and new
waiters can wait for each other.

Waiting jobs read the file on every pass, so a change applies at once and they
all agree on who is next. Nothing running is interrupted, and unpark requests
still come first. The other jobs wait longer meanwhile, up to
`GRM_SLOTS_MAX_WAIT`. The status views and the dashboard do not know this list.
`grm-status` lists jobs by ticket; the dashboard's queue shows jobs asking for
their units back first, then the others by ticket. So a listed repository's job
can enter before one shown above it, and the dashboard says that this can
happen while jobs of more than one repository are queued.

Holding weights count against capacity. Oversized requests can enter alone.
Default capacity is 6 units; `GRM_SLOTS_MAX_WAIT` defaults to 2700 seconds.
A waiting job's log says so at once and every 30 seconds, with its ticket, the
units in use and how many other jobs are in the gate, never their names.
Each step takes the state lock for a moment only. If another process keeps it
for `GRM_LOCK_WAIT` seconds (default 30), the command gives up with exit 75
instead of stalling every runner's hook: the job fails to start, or its units
are left for reaping. The status view skips the event list after one second
for the same reason.

```text
kind ticket holder-pid holder-start waiter-pid waiter-start units label since
```

`since` is the epoch second of the record's last transition (queued, admitted,
parked, or asking for parked units back); the status views derive wait and hold times from it. Records written
before the field existed read as 0, shown as unknown.

Every field is checked for its exact shape before use: numbers are plain
unsigned integers, the kind is one of three words, the label uses the label
alphabet below. Bash evaluates a variable's value in arithmetic, so an unchecked
field such as `next[$(command)]` would run the command in every gate and status
call. A line that does not match is dropped as corrupt: status commands skip it,
the next writing call removes it, prints a warning and logs a `corrupt` event.
The next ticket is always above every ticket in use, even when the header is
damaged.

The `next N` header records the next ticket. Labels replace characters outside
`[A-Za-z0-9._/:-]` with underscores. `status --raw` prints records after reaping
in memory; neither status mode writes state. Normal status includes capacity,
used units, holders, parked requests, and the queue.

Every locked operation reaps dead holders by PID and Linux start ticks, guarding
PID reuse. Queued records also require a live matching waiter. Zombies count as
dead. `/proc/<pid>/stat` is split after its last `)` because comm can contain
spaces and parentheses. Identity always uses the real process filesystem.

Parking returns units while retaining the original ticket. A parked job does not
block the queue until it requests unpark. Active unpark requests precede queued
jobs and use original ticket order among themselves. Waiter fields identify
active unpark requests too; a killed unpark waiter leaves a parked record without
blocking admissions. No record makes park/unpark a successful no-op.
While unparking, the device holder keeps the device lock idle until its units fit
again, bounded by `GRM_SLOTS_MAX_WAIT`.

The device-lock deadlock argument: every job waiting for the device holds no
units. The lock holder waits only for units held by running jobs that are not
waiting for the device, so those jobs can finish. This assumes every device user
uses parking consistently and takes no additional locks in conflicting order.

After `GRM_SLOTS_MAX_WAIT`, acquire/unpark warns and admits despite capacity or
queue priority. Overcommit remains visible. Notices describe admission and, every
30 seconds of waiting, current records. There is no time-based expiry or daemon.
The guarantee is accounting, not hard quotas; a stuck live holder remains until
it exits or the operator releases it. Reboot clears process identities; do not
share state between machines. Exit 2 means usage/configuration error.

## Job weights

A runner's units (`GRM_RUNNERS`, installed as `GRM_JOB_UNITS`) apply to every job
it runs. List the jobs that differ in `GRM_JOB_WEIGHTS` in `config.env`, one line
each, owner/repository, job id and units:

```bash
GRM_JOB_WEIGHTS=(
  "org/repo-a lint 1"
  "org/repo-b build-apk 2"
)
```

The start hook reads the file for every job, so an edit applies to the next job;
nothing is installed again or restarted. Running and queued jobs keep the units
they asked for. Parking, the status views and the dashboard go by those.

The job id is what the runner gives the hook as `GITHUB_JOB`: the key under
`jobs:`, never its `name:`, in exactly that case. The case of the repository does
not matter.

| Job | `GITHUB_JOB` |
| --- | --- |
| Matrix job | The key, the same for every leg. Legs cannot have their own weights. |
| Job in a reused workflow (`uses: ./.github/workflows/build.yml`) | The key in the reused file, not the key of the job that calls it. `GITHUB_WORKFLOW` is the calling workflow's name. |
| Two workflows with the same job key in one repository | The same id, so one weight for both. |

The first line for a job counts. A line for this repository that cannot be used
(units missing, `0` or not a whole number, or words left over) puts a warning in
the job's log and is skipped; the job takes its runner's units. A weight above
the capacity becomes the capacity, with a warning: the job then runs alone.

A misspelled job id does nothing, without a warning: the hook cannot tell it from
another job's. To see the units a job got, look for `job-slots: admitted` in the
log of its "Set up runner" step, or at UNITS in `grm-status` while it runs.

`config.env` is Bash: a syntax error in it, such as a missing quote, stops every
hook and so every job. Edit a copy, check it and move it into place, so that no
job reads a half-written file:

```bash
cp -p config.env config.new.env
"${EDITOR:-vi}" config.new.env
bash -n config.new.env && mv config.new.env config.env
```

## Job records

The start hook also writes what the runner tells it about the job to
`$GRM_STATE_DIR/jobs/<holder-pid>`, for the status views: one `key value` line
per field the job has, from the runner's variables (`GITHUB_REPOSITORY`,
`GITHUB_WORKFLOW`, `GITHUB_JOB`, `GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`,
`GITHUB_REF`, `GITHUB_HEAD_REF`, `GITHUB_SHA`, `GITHUB_EVENT_NAME`,
`GITHUB_ACTOR`, `RUNNER_NAME`, `GITHUB_SERVER_URL`), plus the pull request
number and title from the event payload (`GITHUB_EVENT_PATH`) when `python3` is
installed. Nothing is fetched over the network.

```text
start 18232718
queued_at 1767268692
arrived 182327
repository org/repo-a
workflow CI
ref refs/pull/7/merge
pull_request 7
pull_request_title Add the thing
```

The first line is the holder's start ticks, so a record never passes to a later
process with the same pid; `queued_at` is when the hook ran,
and `arrived` the same in seconds since boot, which no clock change can move. Values lose control
characters and are cut at 256 characters. The file is written aside and renamed
over, with the mode of the other state files (`GRM_UMASK`). The completion hook deletes it,
and every start hook deletes records whose process is gone. Writing is best
effort: a record that cannot be written never fails the job. `grm-status` only
reads them; job records are diagnostic metadata, not proof of identity.

Records appear for jobs that start after the hooks are updated; jobs admitted
earlier, and holders outside the hooks (`job-slots acquire` by hand), have none
and show as unknown.

While the job runs, the gates add its units, its CPU use at admission and the
start and end of each wait, for the [job history](job-history.md).

## Tool cache clean-up

After each job the completion hook deletes all but the newest `flyctl` version
(`sort -V`) from that runner's own tool cache (`$RUNNER_TOOL_CACHE/flyctl`),
because `setup-flyctl` never removes old ones. Folders not named like a version
are left alone, a symlinked `flyctl` folder is not followed, and a failure
never blocks releasing the slot.

## Runner log clean-up

The same hook deletes files older than `GRM_RUNNER_LOG_DAYS` (default 14, `0`
keeps everything) from the `_diag` folder of the runner that ran the job. It
finds that runner from the running worker process. Links are neither followed
nor deleted, and nothing written since the job began is touched. There is no
timer: a runner without jobs keeps its logs. A failure never blocks releasing
the slot.

The runner itself deletes its `Runner_*` and `Worker_*` logs after 30 days, so a
number above that only affects what it leaves in subfolders.

## Run durations

Before deleting a job's record, the completion hook appends how long the job
was on the host to `$GRM_STATE_DIR/durations.log`, so the status views can say
what a running job is expected to take:

```text
epoch seconds repository job workflow...
1767269410 1462 org/repo-a test CI checks
```

`seconds` runs from the start hook (`queued_at`) to the completion hook, so it
includes any wait for slot units or the device, the same span the dashboard
counts as "on the host". Only a whole record of the completing process counts
(repository, job, workflow and `queued_at`); whitespace in the repository and
job becomes `_`, and the workflow is the rest of the line.

The runner gives the completion hook no job result, so every run that reaches
the hook is a sample: passed, failed or cancelled. A run whose runner was
killed never reaches it and leaves none; a completion hook run by hand
(`--holder`) on a job still running logs a short one, which the median
mostly ignores. Matrix jobs share their job id
(`GITHUB_JOB`), so their legs share one history.

`grm-status --json` gives each job the seconds of the newest ten runs of the
same repository, job and workflow
([`recent_durations`](status-json.md#schema-version-1)); the dashboard turns them
into an estimate. The log is written like the [event log](events.md): best
effort under `durations.lock`, never failing a hook, waiting at most one second
for the lock, and cut back to the newest `GRM_DURATIONS_MAX` lines
(default 1000) once it passes twice that. `GRM_DURATIONS_MAX=0` turns it off.
