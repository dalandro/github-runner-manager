The completion hook deletes runner logs older than 14 days, in the folder of the runner whose job just ended. It is a hook and not a timer because a runner only writes logs by running jobs.

The runner already deletes its own job logs after 30 days (`_defaultLogRetentionDays`), so the same number here would free almost nothing: under 1 MB of 1.4 GB on the host it was written for. 14 days frees about 470 MB there and still covers the runs anyone goes back to. `GRM_RUNNER_LOG_DAYS` sets it.
