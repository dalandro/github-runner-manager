Each finished job leaves one line with its working time, its waits and its CPU seconds, and `grm-report` ranks jobs by working time. Waiting says how busy the host was, not which job is worth speeding up, so it is only shown with `--waits`.

Left out: peak memory, because every figure the unit's cgroup offers can include earlier jobs ([why](../job-history.md#the-line)), and pass or fail, which the runner does not tell the hook.
