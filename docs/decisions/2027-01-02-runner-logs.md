The completion hook deletes runner logs older than 30 days, in the folder of the runner whose job just ended. It is a hook and not a timer because a runner only writes logs by running jobs.

The runner already deletes its own job logs after 30 days (`_defaultLogRetentionDays`), so this default frees little: under 1 MB of 1.4 GB on the host it was written for. Keeping 14 days there would free about 470 MB. `GRM_RUNNER_LOG_DAYS` sets it.
