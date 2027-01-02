One weight per repository does not fit: a half-hour Android build and a one-minute check in the same repository took the same units. `GRM_JOB_WEIGHTS` in `config.env` gives single jobs their own, by repository and job id; all others keep their runner's units.

It is a list in the host's config and not a setting in the workflows, because the host's owner sets what its capacity means, and a pull request can change a workflow. The start hook reads it for every job, so an edit needs no install or restart. A bad line warns and falls back: a typing mistake in a weight should not fail a build.
