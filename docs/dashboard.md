# Dashboard

A local, read-only web page that answers at a glance what the gates are doing:
which runners are up, busy or idle; how full the slot pool is and who holds how
many units; who is waiting and for how long (jobs back from the device first,
then by ticket; a repository [let in first](job-slots.md) can still enter
earlier); who has the device lock, for how long, and whether the watchdog
considers it stale; load and memory against the gate thresholds; free disk
space; and the most recent events.

![Dashboard with demo data](images/dashboard-desktop-light.png)

All data in the screenshots is the bundled demo reading, which is invented.

```bash
bin/grm-dashboard --demo      # invented data, nothing on the host is read
bin/grm-dashboard             # this host, through grm-status --json
bin/grm-dashboard --port 4300 # default port is 4290 (or GRM_DASHBOARD_PORT)
```

Then open <http://127.0.0.1:4290>. The first start fetches the Hex packages
(network) and compiles; later starts take a few seconds.

`GRM_STATUS_COMMAND` replaces `grm-status`: the path of one executable, run
with `--json` (no shell, no other arguments), that prints [schema 1](status-json.md).

## Cost, and the fallback

The dashboard is the one part of this toolkit that needs more than Bash: Erlang
and Elixir, at the versions in `dashboard/.tool-versions`. Nothing else depends
on it, and it changes no state. Without Elixir the same information is available
in the terminal:

```bash
bin/grm-status --watch   # the text view, repeated every 2 seconds
bin/grm-status --json    # the document the dashboard reads
```

## Counting jobs GitHub is holding

Off unless switched on. `grm-status` sees a job only once a runner has taken it,
so with every runner busy the page can say "0 waiting" while jobs queue on
GitHub. With a read-only token the dashboard asks GitHub too, and the capacity
strip gains a line under what waits here: `5 on GitHub, 1m 30s ago`.

To switch it on:

1. On GitHub: *Settings*, *Developer settings*, *Personal access tokens*,
   *Fine-grained tokens*, *Generate new token*. Pick the owner of the
   repositories, *Only select repositories* and the ones in `GRM_RUNNERS`, and
   one repository permission: **Actions: Read-only** (GitHub adds *Metadata:
   Read-only* itself). Give it an expiry date.
2. Save it as one line in a file only this account can read. Run this in Bash,
   then paste the token and press Enter. The token does not show on the screen,
   and an older file is replaced, whatever its permissions were:

   ```bash
   mkdir -p ~/.config/grm
   (
     read -rsp 'Token: ' token && echo &&
       file=$(mktemp ~/.config/grm/github-token.XXXXXX) &&   # mktemp: mode 600
       printf '%s\n' "$token" > "$file" &&
       mv -f "$file" ~/.config/grm/github-token
   )
   ```

3. In `config.env`, give every runner in `GRM_RUNNERS` the labels it was
   registered with. The count goes by them: a runner without any is named on the
   page as one that can't be counted, and a job that asks for a label missing
   from its line is left out.
4. In `config.env`: `GRM_GITHUB_TOKEN_FILE="$HOME/.config/grm/github-token"`, then
   restart the dashboard.

- **What counts**: queued jobs in the repositories in `GRM_RUNNERS` whose labels
  one of those runners all has: its labels there, plus the ones GitHub gives
  every runner (`self-hosted`, `linux`, the architecture).
- **Two counts, never one sum**: what waits here is seconds old, GitHub's count is
  minutes old. A job that a runner took in between is in both until GitHub is
  asked again, and one that has already finished can still be in GitHub's. That
  is why it shows its age.
- **When GitHub can't be asked** (an error, a rate limit, a refused token, no
  runners in `GRM_RUNNERS`, or an answer over ten minutes old) the strip says so
  instead of showing 0. The reason is in the dashboard's log, never the token.
- **How often**: every two minutes, in the background; no page waits for it. One
  count is two requests per repository and one per active run. 13 repositories
  with nothing running take 26 requests, 780 an hour. The wait grows with the
  size of a count, so a working count stays under 2,000 an hour. After a failure
  the wait doubles, up to 15 minutes, and a rate limit is waited out for as long
  as GitHub asks.
- **GitHub's limit is shared**: an account has [5,000 requests an
  hour](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api)
  for all its tokens, its `gh` commands and the apps acting for it together. The
  count takes 16% of that in the example above and at most 40%. If other tools
  on the account use a lot, either can run into the limit: then the strip says
  GitHub couldn't be asked, and the other tools are refused until the hour ends.
- **Limits**: a fine-grained token covers one owner. With runners for several
  owners GitHub refuses the others, and the strip says it couldn't be asked. So
  it does for a repository with over 100 queued or running runs, a run with over
  100 jobs, or a count that needs over 150 requests (more than 75 repositories,
  or fewer with many active runs). The relay page, the demo and `grm-status` do
  not have the count.
- **The token's reach**: it can read runs and logs of the chosen repositories and
  change nothing. While runners and the dashboard share an account, every job
  on this host can read the file ([separate
  accounts](runner-units.md#separate-accounts)). Leave this off if a job you do
  not trust can run here.
- GitHub Enterprise Server: `GRM_GITHUB_API_URL="https://<host>/api/v3"`.

## Security

Without a viewer list the dashboard asks no login, so it must stay local; with
one, served to a private network, only listed viewers see it, from anywhere.

- The endpoint binds 127.0.0.1 only; `bin/grm-dashboard` has no option to bind
  anything else. The one exception is the [hosted relay](relay.md) image,
  which shows only what the host pushes to it and asks for a password.
- **Never expose the port**: no port forward, no `0.0.0.0`, no public reverse
  proxy or tunnel. To look from another machine use an SSH tunnel, which keeps
  the request local on the host: `ssh -L 4290:127.0.0.1:4290 user@host`, then
  open `http://localhost:4290` on your side. To look from a phone, use a
  private-network proxy on the same machine: [remote-access.md](remote-access.md).
- Requests whose `Host` header is not `localhost` or `127.0.0.1` get a 403.
  Without that check, a web page open in a browser on the host could reach the
  loopback port through DNS rebinding.
- The WebSocket accepts pages from the same two names only (`check_origin`).
- More names can be allowed, exactly and one by one, with `--allow-host` or
  `GRM_DASHBOARD_ALLOWED_HOSTS`, for the private-network proxy above. One list
  (`DashboardWeb.AllowedHosts`) feeds the `Host` check, the socket origin check
  and the content security policy. Forwarded headers are never read.
- An extra name needs a viewer list (`--viewer` or `GRM_DASHBOARD_VIEWERS`):
  the identities the private-network proxy names in its identity header.
  Without one the dashboard refuses to start. With one, every request needs a
  listed identity, loopback ones included, and the live socket checks the
  signed session again when it connects. Details and limits, including what a
  process on this machine can still do:
  [remote-access.md](remote-access.md#viewers).
- At most 4 acceptors with 32 connections each; a phone and a laptop need a
  handful.
- The page is view-only by construction: it handles no events from the
  browser, has no forms and no parameters, and a test flags the usual ways
  that would change. A job's detail view is part of the rendered page and
  opens as a browser popover (`popovertarget`), so opening one sends nothing
  to the server. Its links go to the job's GitHub server only when every part
  has the exact shape GitHub gives it (owner/name, numeric run id, hex commit,
  an `http(s)` origin); they open in a new tab without a referrer.
  The status command is started with a fixed argument vector from
  configuration; nothing a request carries can reach it.
- In relay mode, and only there, one route takes input: `POST /ingest`, where
  the runner host pushes its status with a push token. A relay runs no status
  command. See [Relay mode](#relay-mode).
- A content security policy allows scripts and styles from the dashboard itself
  only, with no inline code. Values from the status document are escaped by the
  templates.
- It makes no requests to other machines unless `GRM_GITHUB_TOKEN_FILE` is set.
  Then it sends GET requests to GitHub's API only, over checked TLS, and follows
  no redirect; the token is in no page, log or command line.
- It is read-only. `grm-status --json` creates no state, never probes the device
  lock, and never signals a process; the dashboard only runs that command.

What it shows is still information about the host (repository names, job names,
branches, pull request titles, who started a run, process ids), which is one
more reason to keep it local. Every job on the host
can read the same information directly while runners and the dashboard share
an account: see [runner-units.md](runner-units.md#separate-accounts).

## How it works

```mermaid
flowchart LR
  gates["job-slots, with-device-lock,\nstale-lock-watchdog"] -- state files, events.log --> status["grm-status --json"]
  proc["/proc, systemd"] --> status
  status -- "schema 1 JSON" --> source["Dashboard.Source.Command"]
  demo["priv/demo/status.json"] --> demosource["Dashboard.Source.Demo"]
  source --> poller["Dashboard.Poller"]
  demosource --> poller
  poller -- "PubSub: snapshot or read time" --> live["StatusLive (one per open page)"]
```

**The seam is `grm-status --json`** ([schema](status-json.md)). The dashboard
knows nothing about state files, locks or `/proc`; the Bash side knows nothing
about the dashboard. The schema is versioned and the Elixir side rejects a
version it does not know instead of guessing.

| Module | Job |
| --- | --- |
| `Dashboard.Source` | Behaviour for "read the host once". `Source.Command` runs the status command under `timeout`; `Source.Demo` replays the bundled reading; `Source.Relay` serves the last push (see [Relay mode](#relay-mode)). |
| `Dashboard.Status` | Parses the document into structs at the boundary. A wrong type or missing field is an error naming the field. Enumerated values map through explicit clauses; no atoms are created from input. |
| `Dashboard.Overview` | Pure functions for everything derived: runner activity, pool use, queue order, waits, lock condition, load gate, formatting. `now` is always an argument. |
| `Dashboard.Snapshot` | The latest reading plus whether reading currently fails, and since when. |
| `Dashboard.Poller` | The one long-lived process: owns the timer, the last good reading and the failure count. |
| `Dashboard.GitHubWaiting` | Counts the jobs GitHub is holding. Its `Client` makes the requests; its `Poller`, started only with a token file, owns the timer and the last count. |
| `DashboardWeb.StatusLive` | Subscribes to the poller's topic; renders function components from `StatusComponents`. |

Supervision is `rest_for_one` in dependency order: PubSub, a task supervisor,
the poller, the GitHub poller when switched on, the endpoint. Each read runs as a supervised task, so a slow or
crashing status command neither blocks page loads nor takes the poller down.

**Refresh.** The poller reads every 2 seconds (`GRM_DASHBOARD_INTERVAL_MS`) and
broadcasts a snapshot when the picture differs from the previous one, ignoring
the document's own timestamp. An unchanged good reading sends only its read
time. Pages keep a one-second clock, so waits and hold times count up between
readings without a message from the gates. One reading serves every open page.

The header's "updated · last change" separates the last successful host read
from the last change to runners, slots, queue, lock or events. Load,
memory and disk space are sampled without moving the change time; failure or
recovery to the same picture does not move it either.

**When reading fails** the last good reading stays on screen; the verdict turns
to "Stale data", with its age and the read error. Retries back off
exponentially to 30 seconds and return to the normal interval on the first
success. If no reading has ever succeeded the page says so and shows no cards.
If the browser loses the dashboard itself, the page says it is disconnected.

**Demo mode** serves `dashboard/priv/demo/status.json` re-based to the current
time on a ten-minute loop, with a little drift in the load figure so the page
visibly updates. The same file is the fixture for the ExUnit tests, and a bats
test checks that it has exactly the shape real `--json` output has.

### Polling, not file watching

Watching the state directory looks cheaper but would miss most of what the page
shows. Load and memory come from `/proc`, disk space
from `df`. Whether a holder is still alive is
process state: a crashed job changes no file until the next gate command reaps
it. Runner state is systemd's. Wait times change with the clock. A watcher would
therefore need a timer as well, plus a dependency and its platform quirks, to
save one short command every two seconds. Polling a single command also keeps
the seam in one place.

### Why LiveView

| Option | Trade-off |
| --- | --- |
| LiveView (chosen) | Server-rendered and pushed on change, so the page never shows a half-updated picture and needs no client code of its own. One read serves all pages. State parsing and derived values are plain, testable Elixir. Costs an Elixir toolchain on the host. |
| Static page polling the JSON | Smallest footprint and no toolchain, but still needs something to serve the JSON locally, moves all derivation into untested browser script, and each open page polls on its own. |
| Terminal UI | No browser needed; poor on a phone over a tunnel, and no better than `grm-status --watch`, which already exists. |
| Prometheus and Grafana | Right for history and alerting across hosts. Two more services to run and secure on a modest machine, and a queue in ticket order or a lock holder is awkward as time series. |

### Dependencies

| Package | Why |
| --- | --- |
| `phoenix`, `phoenix_live_view`, `phoenix_html` | The web layer and its templates. |
| `bandit` | The HTTP server. |
| `jason` | JSON decoding. |
| `lazy_html` (tests only) | Required by `Phoenix.LiveViewTest`. |

There is no database, mailer, translation layer or asset pipeline. The
stylesheet is one hand-written file and the LiveView client is served as
shipped inside the Hex packages, so there is no Node, bundler or CSS toolchain
to install and nothing to download at build time beyond Hex packages.

## Reading the page

Every state has words and a shaped icon; colour reinforces it. Light and dark
follow the system setting; the header button overrides it.

- **Verdict**, first: red *attention* for down runners, no configured runners,
  jobs on unlisted runners, a stale lock or an unclaimed lock, in that order.
  Otherwise amber for jobs queued, parked or held by GitHub (here and on GitHub
  named apart), heavy steps held while busy, or a job that has taken longer than
  each of its recent runs (the last ten, the ones its estimate uses; passing the
  estimate itself marks only the job's own row). Otherwise green *all clear*,
  with the running count or "nothing running, nothing waiting". Details show
  slot waits, device waits, running jobs, any held heavy steps and which jobs
  are slow.
  A failed read replaces the verdict with the stale message.
- **Capacity strip**: runners busy and idle/down; slot units used/free; total
  waiting, split between slots and device, with the longest slot wait, and
  GitHub's count on its own line when switched on. Three
  cells stay across on a phone. Coloured edges and icons flag down runners,
  overcommit and waiting work.
- **Cards**: queue first, then runners and slots; device lock, host and events
  follow. Two columns on wide screens, one on a phone.
- **Runners**: *Running* (holding units or outside the slot gate), *Waiting for
  slots*, *Waiting for device* (parked, units returned) and *Down* (unit not
  active), in that order. A busy runner's row names the job and its pull
  request, or its branch; the repository shows when those are unknown or the
  runner is not named after it. Idle runners share one line at the end. Jobs
  match runners through their worker process id.
- **Job slots**: one cell per unit while units are used. Hatched cells past
  capacity mean overcommit: an oversized job entered alone or a job passed
  the maximum wait. A line under the bar says what its fills mean when two or
  more jobs share it. Below that, only jobs that no row in the runners card
  shows, such as a wrapper run by hand, or the older of a process's two tickets.
  **Queue** lists jobs asking for their units back after
  the device first, then the others, each by ticket, with the job's name and
  pull request or branch, and wait times. Repositories in `slots/first`
  ([job slots](job-slots.md)) go in earlier than their place shows; the page
  cannot see that list, so the card mentions it whenever jobs of more than one
  repository are queued.
- **Job details**: every job the slot gate knows (in the queue, running,
  parked) opens a detail view from its row: tap or click anywhere on the row,
  or focus its name and press Enter. It is a drawer at the right on a wide
  screen and a sheet from the bottom on a phone; Escape, the Close button or a
  tap outside closes it. It shows the repository, workflow and job, the run, the
  pull request with its title when the run belongs to one, the branch, the
  short commit, event, actor, runner, units, what the job waits on and its place
  in the queue, when it reached the host, when it last got its units, how long it
  has been on the host and what it is expected to take. Pull request and
  commit link to the job's GitHub server (`GITHUB_SERVER_URL`). When the run's
  address is known, **Cancel on GitHub** under its number opens it in a new tab.
  A viewer with permission can cancel the run there. All of it comes from the
  [job record](job-slots.md#job-records) the start hook writes, through
  `grm-status --json`; the page fetches nothing. A job admitted before the
  hooks recorded jobs, or a field the record lacks, reads "unknown".
- **Expected run time**: each job on a runner row, and its detail view, shows
  how long it has been on the host against the median of the last ten runs of
  the same repository, job and workflow ([run durations](job-slots.md#run-durations)),
  the way Rundeck shows a running job against its average: a bar that fills,
  "about N min left", then amber "over expected" once it passes the
  median. With fewer than three runs logged it says "no estimate yet". The
  median rather than the mean, because the runner does not tell the hook
  whether a run passed: one run that failed early or hung moves a median
  little. The relay view shows it too; durations are numbers only.
- **Device lock**: *Held* by a live wrapper, the lock's proper holder however
  long it takes; *Unclaimed* when its wrapper is gone; *Stale* when the watchdog
  reports a leftover process. The page never stops jobs.
- **Host**: "Heavy steps may start" when the gate is open; "Heavy steps are
  held" when closed while work runs or waits; "Would hold heavy steps" when
  idle. Only actual holding is amber: an idle host has no work to delay.
  Reasons name load/memory limits or missing readings. The meters label their
  threshold at mid-scale; load at or above its limit also shows the multiple.
  *Free on the runners' disk* becomes *Free on the GRM_DISK_PATH disk* when that
  setting names another, and *Free on the Windows drive* under WSL when that
  drive has less room. Below `GRM_MIN_DISK_MB` it turns amber, and so does the
  top line. That is only a warning: no gate checks the disk. A Windows drive
  that cannot be read is left out without a word here; `grm-status` names it.
- **Quiet**: empty queue, unused slots, free/absent device lock and empty events
  become muted rows below the cards, in that order. No empty cards or pool.
- **Freshness**: "updated" is the last successful read of the host; "last
  change" is when runners, slots, queue, lock or events last changed. A quiet
  host still updates; load/memory samples do not move the change time.

![Problem states](images/dashboard-problems-light.png)

| Dark | Phone | Idle host, phone |
| --- | --- | --- |
| ![Dark theme](images/dashboard-desktop-dark.png) | ![Phone width, dark](images/dashboard-phone-dark.png) | ![Idle host at phone width, quiet panels collapsed](images/dashboard-idle-phone-light.png) |

The problem and idle shots use the other demo readings in `dashboard/priv/demo/`:
`GRM_DASHBOARD_DEMO_FILE="$PWD/dashboard/priv/demo/problems.json" bin/grm-dashboard --demo`
(or `idle.json`; the path must be absolute, since the server runs in `dashboard/`).

## Relay mode

A relay shows what a runner host pushes to it instead of reading a host. It is
the first step towards viewing the board from a phone without a private
network: the host sends its `grm-status --json` document out, and the relay,
which can never reach the host, serves the board from the last one it got.
Started by `bin/grm-dashboard` it listens on 127.0.0.1 like every other mode;
the [hosted relay](relay.md) is the same mode in a container on Fly.io, with
a viewer password and rate limits.
On the host, [`bin/grm-relay-push`](relay-push.md) sends the
`grm-status --json --public` document; the example below pushes the demo
document by hand.

```bash
token=$(openssl rand -hex 32)
GRM_RELAY_PUSH_TOKENS=$token bin/grm-dashboard --relay --port 4391 &
# Once it answers: a push carries one token; the relay may accept several
# (comma-separated).
curl --config <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
  --data-binary @dashboard/priv/demo/status.json http://127.0.0.1:4391/ingest
# {"next_push_seconds":300}: no page is open; open one and the next reply says 5
```

- `POST /ingest` is the one route that takes input, and exists only in relay
  mode (any other mode answers 404). It has its own pipeline: no session, no
  CSRF token, no HTML.
- A push needs `Authorization: Bearer <token>` with one of the tokens in
  `GRM_RELAY_PUSH_TOKENS`, each 32 or more visible characters, compared in
  constant time. Several tokens let a new one overlap the old while rotating.
  Tokens come from the environment only, never from the command line.
- The body is read only after the token passed, and at most 128 KB of it
  (413 above that). It must be a schema 1 document; the same parser as every
  other mode reads it (422 otherwise). A document generated before the last
  accepted one is refused (409), unless the last push is over ten minutes old,
  which reads as the host's clock having stepped back.
- The reply to a good push is `{"next_push_seconds": N}`: while a board page
  is open, N is `GRM_RELAY_INTERVAL_SECONDS` (default 5); otherwise it is
  `GRM_RELAY_IDLE_INTERVAL_SECONDS` (default 300, or the interval when that is
  longer), so a hosted relay can sleep between pushes. Both take 2 to 900
  seconds, and the idle one is never shorter. A page counts as open while its
  live socket is connected (`Dashboard.Relay.OpenPages`), which needs a
  sign-in where there is a password. The host learns of a page opened only at
  its next push, so a page opened after a quiet spell shows a push up to five
  minutes old until then; the page's footer says so. Setting both to 5 pushes
  every 5 seconds always. Refusals name their reason and echo nothing that was
  sent.
- The latest push is kept in memory only (`Dashboard.Relay.Inbox`); a restart
  empties it until the next push. The page reads it every second
  (`GRM_DASHBOARD_INTERVAL_MS` does not apply), and "updated" is when the push
  arrived.
- After three missed pushes, and at least 30 seconds, the board keeps the last
  picture and turns to "Stale data": the relay cannot reach the host, it can
  only wait. Missed pushes count in the wait the host was told with its last
  push: 30 seconds after a push told 5, 15 minutes after one told 300. Before
  the first push the page says no report has arrived.

- With `GRM_RELAY_VIEWER_PASSWORD` set, the page asks for that password too,
  on loopback as on the hosted relay, and wrong passwords and tokens are
  rate-limited ([hosted relay](relay.md#security)).

The relay modules: `Dashboard.Relay` (settings, push cadence, staleness),
`Dashboard.Relay.Ingest` (token and order decisions, pure),
`Dashboard.Relay.Inbox`, `Dashboard.Relay.OpenPages`, `Dashboard.Source.Relay`,
`DashboardWeb.IngestController`, and for the viewer password and rate limits
`DashboardWeb.RelayLogin`, `DashboardWeb.Plugs.RelayLogin`,
`Dashboard.Relay.Throttle` and `Dashboard.Relay.Limiter`.

## Running it permanently

`systemd/grm-dashboard.service.in` is a template for a systemd user unit; the
comment at its top has the commands. Nothing installs it for you. The service
runs a built release, never the source: build it once, and again after each
update of the checkout:

```bash
cd dashboard && mix deps.get --only prod && MIX_ENV=prod mix release
```

The unit sets `GRM_DASHBOARD_RELEASE_ONLY=1`, which makes the launcher stop
with a message instead of fetching packages over the network and compiling
whatever is in the checkout at each start. The unit also caps memory and
tasks; a user unit's caps take effect only where the user manager has the
`memory` and `pids` controllers delegated (cgroup v2), and are ignored
otherwise. Check with
`cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers`.
A built release always wins over the source for `bin/grm-dashboard` run
by hand too, but the launcher refuses one older than any file in the source
(`lib`, `config`, `assets`, `priv`, `mix.exs`, `mix.lock`), so a forgotten
rebuild stops the start instead of running old code. If the checkout path contains spaces, quote it in the unit's
`ExecStart`.

## Development

```bash
cd dashboard
mix deps.get
mix check          # format check, compile with warnings as errors, tests
```

`test/dashboard.bats` covers the launcher without Elixir.
`test/dashboard-smoke.bats` starts the real server in demo mode and checks that
it listens on 127.0.0.1 only, serves the page, refuses path traversal and
foreign `Host` headers, answers to one extra allowed name, completes a WebSocket
handshake for allowed origins only, and exits on TERM. It also starts relay
mode and checks that a push is kept with the token only and then shown. Both
are skipped where Elixir is absent.

## Not verified

The dashboard has been exercised with demo data, with stubbed status commands,
and against `grm-status --json` under the bats suite's stubs. It has not been
run against a host with real runners, real systemd units or a real device lock,
nor for days at a time. The GitHub count has been tested against a stand-in
server only, never with a real token.
