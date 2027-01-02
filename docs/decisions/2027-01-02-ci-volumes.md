A `docker` wrapper on the runner units' PATH makes the runner remove a service container's anonymous volumes with the container. 369 of them had piled up to 21.5 GB on one host.

Considered instead: the job-completed hook cannot see which volumes were the job's, and `docker volume prune` reaches every unused anonymous volume on the host. The wrapper changes one exact call from the job worker, so a job's own docker commands behave as before. See [runner units](../runner-units.md#docker-volumes).
