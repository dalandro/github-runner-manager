# Hosted relay

The hosted relay is the dashboard in [relay mode](dashboard.md#relay-mode)
on the internet, so a phone can see the board without a private network. The
runner host pushes its public status out ([`bin/grm-relay-push`](relay-push.md));
the relay never reaches the host. `dashboard/Dockerfile` builds it and
`dashboard/fly.toml.example` runs it on Fly.io: one small machine. The relay
sets the pace: it asks the host for a push every 5 seconds while a board page
is open and every 5 minutes otherwise
([relay mode](dashboard.md#relay-mode)). So the machine can suspend between
pushes while nobody looks, and wakes on the next push or visit; a page opened
then shows a push up to 5 minutes old until the next one arrives.

```mermaid
flowchart LR
  host["runner host<br/>grm-relay-push"] -- "HTTPS POST /ingest<br/>push token" --> fly["Fly proxy<br/>TLS, request cap"]
  phone["phone"] -- "HTTPS, viewer password<br/>then signed cookie" --> fly
  fly --> relay["relay image<br/>0.0.0.0:8080, no host access"]
```

This is the only mode that listens beyond loopback. `bin/grm-dashboard`
refuses `GRM_RELAY_PUBLIC_HOST`, so a dashboard on the runner host never does.

## Settings

The image sets `GRM_DASHBOARD_SOURCE=relay`, `PORT=8080` and
`PHX_SERVER=true`. The rest comes from `fly.toml` (`GRM_RELAY_PUBLIC_HOST`)
and from Fly secrets (the other three).

| Setting | Meaning |
| --- | --- |
| `GRM_RELAY_PUBLIC_HOST` | The relay's public name, e.g. `<your-app-name>.fly.dev`. Turns on the public bind (0.0.0.0), HSTS and `X-Robots-Tag: noindex`, and with Fly's `FLY_APP_NAME` (set on its machines), `Fly-Client-IP`. Relay mode only; the server refuses to boot with it in any other mode. |
| `GRM_RELAY_VIEWER_PASSWORD` | The password the browser asks for: 16 or more visible characters. Required with a public name; optional on loopback. |
| `GRM_RELAY_PUSH_TOKENS` | As in [relay mode](dashboard.md#relay-mode): 32 or more characters each, comma-separated to rotate. Random ones only (`openssl rand -hex 32`, as in step 5): a right token is never throttled, so its randomness is all that stops guessing. |
| `SECRET_KEY_BASE` | Signs the session cookie and the known-browser cookie. Required with a public name, 64 or more characters, so a sign-in outlives a restart. |

## Security

- **Viewer password.** The browser's own password prompt (HTTP basic
  authentication over Fly's TLS); the user name is ignored. A right password
  is recorded in the signed session cookie (`Secure`, `HttpOnly`,
  `SameSite=Strict`, 12 hours), which the live socket checks again when it
  connects; an open board goes back to the prompt when its 12 hours are up.
  The cookie holds a keyed digest of the password, never the password, so a
  new password or `SECRET_KEY_BASE` ends every session (setting a Fly secret
  restarts the machine, so open boards reconnect and are asked again).
- **Push token.** Unchanged from relay mode: compared in constant time against
  every configured token, before the body is read; body capped at 128 KB.
- **Comparisons** of passwords and tokens hash both sides and compare the
  digests in constant time.
- **Rate limits** (`Dashboard.Relay.Throttle`), counted per client: the IPv4
  address, or the IPv6 /64.
  - Ten wrong viewer passwords or push tokens within ten minutes lock that
    client out for ten minutes (429 with `Retry-After`). A locked-out
    client's passwords are refused before they are compared. A right one is
    not counted, so a browser resending the password is never locked out.
  - A hundred wrong attempts within an hour, from all clients together, refuse
    every new sign-in until the oldest of them is an hour old. A viewer
    already signed in keeps the board, and a browser that signed in within
    the last 30 days still gets its password checked, so strangers filling
    the cap cannot lock the owner's phone out. Its own client's lock still
    holds, and such attempts past the full cap have a cap of their own, a
    hundred an hour.
  - The known-browser cookie (`_grm_relay_known`: `Secure`, `HttpOnly`,
    `SameSite=Lax`, 30 days) holds a keyed digest of the password and the
    sign-in time, signed like the session; a new password or
    `SECRET_KEY_BASE` voids it. It grants nothing without the password. It is
    `Lax`, not `Strict`, so a board opened from a link elsewhere still
    carries it.
  - A right push token is never refused for anyone's wrong guesses: a token
    of 32 or more random characters cannot be guessed, and the board must not
    go stale. Only wrong tokens are counted, and on their own: they never
    fill the viewers' global cap. A locked-out client still learns whether
    a token is right, so a token must be random, never chosen.
  - One accepted push a second.
  - Fly's proxy caps the machine at 50 requests in flight
    (`fly.toml.example`); an open board's live socket counts as one.
- **Live socket.** With a viewer password it refuses to connect without a
  sign-in, so nobody without the password can hold connections open, or
  count as an open page and so keep the host pushing every 5 seconds.
- **Client address.** `Fly-Client-IP`, read only with a public name on a Fly
  machine (Fly sets `FLY_APP_NAME` there); anywhere else, the image included
  when run elsewhere, anyone could send it. Without a usable one the
  connection's address is used, which behind Fly is the proxy's, so all such
  requests share one key.
- **Headers.** HSTS for a year, `X-Robots-Tag: noindex, nofollow` and the
  dashboard's existing CSP, `Referrer-Policy: no-referrer` and `Host` check.
  `/robots.txt` is answered under any `Host`, for Fly's health check.
- **Nothing secret in logs.** Request logs carry no headers; tests check that
  neither the password nor a token reaches the log.
- **The container** runs as an unprivileged user, cannot write its own
  release, and starts no Erlang distribution, so only port 8080 listens.

## Deploying to Fly.io

Steps only the owner can do: they need a Fly account, cost money and create
secrets. Run them from a checkout of this repository on any machine with
[`flyctl`](https://fly.io/docs/flyctl/install/) and `openssl`, apart from steps
8 to 10 and 12, which run on the runner host.

1. Update the checkout and enter the dashboard directory:

   ```bash
   git pull && cd dashboard
   ```

2. Sign in and pick a region close to the phone:

   ```bash
   fly auth login
   fly platform regions
   ```

3. Make the app's config from the template, with your app name and region:

   ```bash
   app=<your-app-name> region=<region>
   sed -e "s/<your-app-name>/$app/g" -e "s/<region>/$region/" fly.toml.example > fly.toml
   ```

   `fly.toml` is not tracked; keep it beside the template.

4. Create the app (no machine yet):

   ```bash
   fly apps create "$app"
   ```

5. Make the secrets and store them on Fly. They reach `fly` on its standard
   input, never on a command line or in the shell history. The last line
   shows the password and the token once: put both in a password manager
   (the token goes to the runner host in step 8), then clear the terminal.

   ```bash
   token=$(openssl rand -hex 32)
   password=$(openssl rand -base64 24)
   printf 'GRM_RELAY_PUSH_TOKENS=%s\nGRM_RELAY_VIEWER_PASSWORD=%s\nSECRET_KEY_BASE=%s\n' \
     "$token" "$password" "$(openssl rand -base64 48)" | fly secrets import
   printf 'viewer password: %s\npush token: %s\n' "$password" "$token"
   clear
   ```

6. Deploy one machine and check it:

   ```bash
   fly deploy --ha=false
   fly status
   ```

   `fly status` should list one machine.

7. Check from outside: the health file answers, the board asks for the
   password.

   ```bash
   curl -sS "https://$app.fly.dev/robots.txt"
   curl -sS -o /dev/null -w '%{http_code}\n' "https://$app.fly.dev/"   # 401
   ```

8. On the runner host, as the runners' account, in its checkout: store the
   token from step 5 and point the pusher at the relay. The shell variables
   from the steps above do not exist on this machine: `read` asks for the
   token (paste it; it is not shown or kept in the history), and the app
   name is typed in.

   ```bash
   read -rsp 'push token: ' token; echo
   (umask 077; mkdir -p ~/.config/grm; printf '%s\n' "$token" > ~/.config/grm/relay-token)
   unset token
   printf 'GRM_RELAY_URL=https://%s.fly.dev/ingest\n' '<your-app-name>' >> config.env
   ```

9. Push once:

   ```bash
   bin/grm-relay-push --once   # grm-relay-push: pushed
   ```

10. Install the pusher's user unit: follow the header of
    `systemd/grm-relay-push.service.in`.

11. On the phone, open `https://<your-app-name>.fly.dev`, enter the viewer
    password (any user name) and add the page to the home screen.

12. Check the stale banner, on the runner host with the board open on the
    phone. First wait until the board updates every few seconds: the host
    learns of the open page only at its next push, up to 5 minutes after the
    page opened, and only the push after that one comes 5 seconds later.
    Then stop the pusher, wait, and start it again.

    ```bash
    systemctl --user stop grm-relay-push
    sleep 40   # the board turns to "Stale data" after 30 s without a push
    systemctl --user start grm-relay-push
    ```

    The board shows "Stale data" and how old the last push is, then returns
    to normal within a few seconds of the restart.

### Later

Secrets always go in through `fly secrets import` on standard input; setting
one restarts the machine.

- New viewer password (ends every session); save the one shown, then clear
  the terminal:

  ```bash
  password=$(openssl rand -base64 24)
  printf 'GRM_RELAY_VIEWER_PASSWORD=%s\n' "$password" | fly secrets import
  printf 'viewer password: %s\n' "$password"; clear
  ```

- New push token without a gap: accept both, move the host to the new one
  (step 8, then `bin/grm-relay-push --once`), then drop the old one:

  ```bash
  read -rsp 'current push token: ' old; echo
  new=$(openssl rand -hex 32)
  printf 'GRM_RELAY_PUSH_TOKENS=%s,%s\n' "$new" "$old" | fly secrets import
  printf 'new push token: %s\n' "$new"
  # ... step 8 on the runner host with the new token, then:
  printf 'GRM_RELAY_PUSH_TOKENS=%s\n' "$new" | fly secrets import
  clear
  ```

- Take it down: `fly apps destroy <your-app-name>`, then remove
  `GRM_RELAY_URL` from the host's `config.env` and stop the unit.

## Trying the image locally

```bash
docker build -t grm-relay dashboard
GRM_RELAY_IMAGE=grm-relay test/vendor/bats-core/bin/bats test/relay-image.bats
```

`test/relay-image.bats` runs the image published on 127.0.0.1 only, under a
public name, and checks the health file, the password prompt, a push, the
lockout, the headers, the logs, the user and the listening ports. CI builds
the image and runs it on every pull request; nothing pushes or deploys it.

## Not verified

None of this has run on Fly. In particular:

- Whether Fly's proxy replaces a `Fly-Client-IP` header a client sends. If it
  passes one through, a client could spread its guesses over many keys; the
  global cap of a hundred an hour still holds, and a browser with a
  known-browser cookie gets a second hundred.
- Which `Host` Fly's health check sends (the `/robots.txt` exemption covers
  any), and whether the checks wake or keep awake a suspended machine.
- That a suspended machine resumes with its last push and its rate-limit
  counts; a stopped one starts empty, and the board waits for the next push.
- Slow-request resistance rests on Fly's proxy and its request cap.
- Whether the phone's password manager fills the browser's basic-auth
  prompt; some only fill login forms, and then the password is typed in.
- What the machine costs, and whether it sleeps between pushes. Fly's proxy
  checks every few minutes and suspends a lone machine that has no traffic
  ([autostop reference](https://docs.fly.io/reference/fly-proxy-autostop-autostart/)),
  so with a push every 5 minutes and no page open it should be asleep most of
  the time; with a page open, the page's live socket and pushes every 5 s
  keep it up (at most about $2.19 a month running all the time, by
  [Fly's price list](https://fly.io/docs/about/pricing/) as read 2026-11-19).
