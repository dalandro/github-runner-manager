# Job history

The completion hook appends one line for each finished job to
`$GRM_STATE_DIR/history.log`. `bin/grm-report` reads it to show which jobs are
worth speeding up. Nothing runs on a timer and nothing is fetched.

```text
$ bin/grm-report --days 30
Jobs by total working time, last 30 day(s)
Working time only: time spent waiting for slots, the device or load is left out.

    TOTAL  RUNS    MEDIAN   SLOWEST  UNITS  CORES  JOB
  22m 00s     3    7m 00s   10m 00s      2    3.0  org/repo-a build (CI checks)
   2m 00s     3       40s       50s      2    0.5  org/repo-a lint (CI checks)
```

`--repo NAME` shows one repository and `--waits` adds the ten longest waits. Jobs
run at least three times are also listed when their average CPU use fits another
number of units, counting one unit as an equal share of the cores.

Runs that are missing from the numbers are counted at the end of the report:

```text
Left out: 2 line(s) without a usable time, 1 finished job(s) that could not be written.
```

## The line

Fields are separated by spaces and `-` is unknown. The workflow is the rest of
the line; spaces in other fields become `_`.

| # | Field | |
| --- | --- | --- |
| 1 | finished | Epoch seconds. |
| 2-3 | repository, job | The job id, so the legs of a matrix share it. |
| 4-5 | run id, attempt | |
| 6-7 | event, branch | The head branch for a pull request. |
| 8 | working | Seconds on the host without any of the waits below. |
| 9 | waited | Seconds in any of them; waits at the same time count once. |
| 10 | slots | Of that, queued for slot units. |
| 11 | slots again | Waiting to get them back after the device. |
| 12 | device | Waiting for the device lock. |
| 13 | load | In `wait-for-load`. |
| 14 | units | Held by the job. |
| 15 | CPU seconds | Of the runner's unit, from admission to the end. |
| 16 | peak memory | Always `-`, see below. |
| 17- | workflow | |

The gates add each wait to the [job record](job-slots.md#job-records) when it
starts and when it ends, in seconds since boot, so a clock that is set back or
forward changes none of these times. Only `finished` is the time of day.

A wait that is cancelled or times out ends there. A gate that was killed outright,
or lost the step that started it, cannot say whether the job worked on meanwhile:
working and waited are then `-`, and the report counts the line as left out.

- **Result:** the runner does not tell the hook whether the job passed, so failed
  and cancelled runs count too. A job cancelled before it was admitted has no line.
- **CPU:** only for a runner in a systemd unit named `GRM_UNIT_PREFIX...`. Docker
  containers run outside that unit, so their work is missing.
- **Memory:** the unit's `memory.peak` covers the unit's whole life. Since Linux
  6.12 it can be reset, but only for a program that stays open during the job, and
  it also counts files cached by earlier jobs. Neither is the job's own peak.

## Size

The log is cut back to the newest `GRM_HISTORY_MAX` lines (default 100000) once it
passes twice that: at 250 jobs a day, more than a year and at most about 30 MB.
`0` turns it off. Writing is best effort, like the [event log](events.md), and
never fails a job; one that cannot be written leaves its time in `history.missed`
instead. That fails too when the whole state directory cannot be written.

The log holds repository and branch names. `grm-status`, the dashboard and its
relay never read it; `grm-report` prints names, so mind where its output goes.
