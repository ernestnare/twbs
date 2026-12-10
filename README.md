# twbs

[![CI](https://github.com/ernestnare/twbs/actions/workflows/ci.yml/badge.svg)](https://github.com/ernestnare/twbs/actions/workflows/ci.yml)

A small HTTP/1.1 and HTTPS web server in plain Erlang/OTP, with no
dependencies outside OTP. It serves static files and routes requests to
handler modules you write. It also comes with:

- **REST and OpenAPI**: an OpenAPI 3.1 description built from your
  handlers, served at `/openapi.json` with Swagger UI at `/docs`.
  Requests can be checked against the description, and so can handlers'
  answers.
- **Routing**: path parameters (`/users/:id`), virtual hosts, and
  middleware for your own steps in the request pipeline.
- **Security**: bearer-token auth, CORS, security headers, Content
  Security Policy, Permissions Policy, cross-origin isolation, HSTS, rate
  limits (failed logins included), per-client connection limits, and
  support for running behind a reverse proxy.
- **Web apps**: cookies, signed cookie sessions, and CSRF protection.
- **Streaming**: chunked responses, Server-Sent Events, WebSockets, and
  large uploads written to disk, with `multipart/form-data` parsing.
- **Operations**: `/healthz`, `/metrics` for Prometheus, events for
  monitoring, request IDs, an access log in text or JSON, cache rules for
  static files, changing options and certificates without a restart, a
  graceful stop, and an OTP application with a supervisor.

There's no HTTP/2: put nginx or Caddy in front if you need it (see
[Behind a reverse proxy](#behind-a-reverse-proxy)).

How it works inside, its processes, the state they share and the path a
request takes, is in [DESIGN.md](DESIGN.md).

## Requirements

Erlang/OTP 27 or 28, and [rebar3](https://rebar3.org). CI tests both
OTP versions on Linux, Windows and macOS.

## Quick start

twbs is a rebar3 project. From the project folder:

```powershell
rebar3 compile
rebar3 shell
```

`rebar3 shell` compiles twbs, starts an Erlang shell, and starts the
`twbs` application with `config/sys.config` (see
[Running it as an application](#running-it-as-an-application)). For a
server of your own instead, start the shell without the application and
start one from it:

```powershell
rebar3 shell --start-clean
```

```erlang
1> twbs:start(#{port => 8099}).
twbs listening on http://127.0.0.1:8099/
twbs listening on http://[::1]:8099/
twbs serving c:/.../priv/www
{ok,<0.90.0>}
2> twbs:add_route("/demo", twbs_demo).
ok
```

Open http://localhost:8099/ for the files in `priv/www/`, and
http://localhost:8099/demo for the example handler. `twbs:stop()` stops
the server; `twbs:start()` with no options uses port 8080.

By default it listens on loopback only. `twbs:start(#{ip => any})` opens it
to the network.

### Using it from another project

To use twbs from another rebar3 project, add it to that project's
`rebar.config`:

```erlang
{deps, [{twbs, {git, "https://github.com/ernestnare/twbs.git", {branch, "main"}}}]}.
```

To deploy, build a release:

- **Linux or macOS:** `rebar3 release` builds one in `_build/default/rel/twbs`
  that uses the machine's own Erlang. Start it with `bin/twbs foreground`,
  or `bin/twbs daemon` in the background. On Linux, `install-service.sh`
  runs it as a systemd service (see below).
- **Windows, or a machine without Erlang:** use `rebar3 as prod release`,
  which puts ERTS inside the release (`_build/prod/rel/twbs`). On Windows
  the release must carry its own ERTS: the start script takes the release
  root from where ERTS is. `start.cmd` in the release's folder runs it in
  a window (see below), and `install-service.ps1` as a Windows service.
  Not `bin\twbs.cmd console`: it needs `werl.exe`, which OTP 26 and later
  don't have.

To run a Windows release in a window, double-click `start.cmd` in its
folder, or run it from a terminal. It runs `start.ps1`, which replaces the
placeholder cookie with a random one, writes the `erl.ini` that tells
`erl.exe` where the release is, creates `data\api_tokens` with a random
token for `/api` unless it exists, and starts the node with an Erlang
shell. `q().` stops it. If it can't start, the window stays open with the
error.

The release's `sys.config` comes from `config/sys.config`. Relative paths
in it (`docroot`, `access_log`, `users_file`, `upload_dir` and the HTTPS
certificate files) are resolved against the release's root folder,
wherever the node starts (a Windows service starts in ERTS's `bin`
folder).

Its `vm.args` comes from `config/vm.args`, which keeps Erlang distribution
and epmd on loopback and names the node `twbs@127.0.0.1`. **Replace its cookie before running a release**:
anyone who has the cookie can run any code on the node, as the account the
service runs as. The value in the repository is a placeholder.
`start.cmd` and the `install-service` scripts replace it for you; to do
it by hand, for example in PowerShell, in the deployed copy:

```powershell
$bytes = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$cookie = -join ($bytes | ForEach-Object { $_.ToString("x2") })
(Get-Content releases\0.7.0\vm.args) -replace 'REPLACE_WITH_A_RANDOM_COOKIE', $cookie | Set-Content releases\0.7.0\vm.args
```

The app's metadata lives in `src/twbs.app.src`. rebar3 turns it into
`twbs.app`, with the module list filled in, under `_build`.

To run it as a Windows service, copy `_build/prod/rel/twbs` to a folder
only administrators can change, such as `C:\ProgramData\twbs` (not under
`_build`: the next `rebar3 as prod release` replaces it, and `_build` is
safe to delete). Then, from a PowerShell opened with
"Run as administrator":

```powershell
powershell -ExecutionPolicy Bypass -File C:\ProgramData\twbs\install-service.ps1
```

The script, which every release has in its root folder, replaces the
placeholder cookie with a random one, so you need not do it yourself.
Then it:

- locks the folder down: administrators and SYSTEM have full control;
  LocalService may read it and write only to `data\` and `log\`; other
  users get nothing, since `vm.args` holds the cookie;
- creates `data\api_tokens` with one random token for `/api`, unless the
  file exists (it doesn't print the token: an administrator can read it
  in the file);
- installs the service `twbs_0.7.0`, set to start with Windows, run as
  `NT AUTHORITY\LocalService` and restart the node if it dies;
- gives the service's registry key
  (`HKLM\SOFTWARE\Ericsson\Erlang\ErlSrv\1.1\twbs_0.7.0`) the same rights,
  with LocalService read only: erlsrv keeps a copy of `vm.args` there,
  cookie included, and by default every user can read it;
- starts it and waits for `/healthz`.

It writes what it did to `install.log`. `uninstall-service.ps1` stops
and removes the service.

To update the service, build the new release and run *its*
`update-service.ps1`, as administrator, from the project folder:

```powershell
powershell -ExecutionPolicy Bypass -File _build\prod\rel\twbs\update-service.ps1
```

It updates `C:\ProgramData\twbs` (another installed copy is given with
`-Target <folder>`). It stops the service, moves the installed `bin\`,
`lib\` and `releases\` to `previous\`, copies the new ones in, keeps the
installed cookie, `data\` and `log\`, and starts the service again. A new
twbs or ERTS version changes the service's name or start program, and a
changed `vm.args` needs a new copy in the registry, so after any of those
it removes the old service and runs `install-service.ps1`. It writes what
it did to `update.log`. To go back, run `uninstall-service.ps1`, move the
folders in `previous\` back in place of the new ones, and run
`install-service.ps1`. To add or revoke an API token, edit
`data\api_tokens` as administrator, then restart the service.

### As a Linux service (systemd)

Build the release on Linux, as an ERTS built on Windows doesn't run there.
`rebar3 as prod release` puts ERTS inside, so the server needs no Erlang
of its own; a plain `rebar3 release` uses the `erl` on systemd's `PATH`
(`/usr/bin` for a distribution's Erlang package). Copy the release to a
folder such as `/opt/twbs`, then:

```bash
sudo cp -r _build/prod/rel/twbs /opt/twbs
sudo /opt/twbs/install-service.sh
```

The script, which every release has in its root folder:

- creates the system user `twbs`, with no login and no home folder;
- replaces the placeholder cookie with a random one;
- locks the folder down: root owns it, `twbs` may read it and write only
  to `data/` and `log/`, other users get nothing;
- creates `data/api_tokens` with one random token for `/api`, unless the
  file exists (it doesn't print the token: root can read it in the file);
- writes `/etc/systemd/system/twbs.service`, which runs
  `bin/twbs foreground` as `twbs`, restarts it if it dies and starts it at
  boot. The rest of the system is read-only to it (`ProtectSystem=strict`),
  and what it creates, such as logs and `users.dets`, only `twbs` and root
  can read (`UMask=0027`);
- starts it and waits for `/healthz`.

It writes what it did to `install.log`. Then `systemctl status twbs`,
`systemctl restart twbs` and `journalctl -u twbs` work as for any service.
`uninstall-service.sh` stops and removes the service; the folder and the
`twbs` user stay (`userdel twbs` removes the user).

To update, stop the service, replace `bin/`, `lib/`, `releases/` and
`erts-*/` with the new release's, and run the new `install-service.sh`:
`data/` and `log/` are kept, and the new `vm.args` gets a new random
cookie. For a port below 1024, such as 80, add
`AmbientCapabilities=CAP_NET_BIND_SERVICE` to the unit's `[Service]`
section, or put nginx or Caddy in front (see
[Behind a reverse proxy](#behind-a-reverse-proxy)).

## Running it as an application

`twbs_app` starts a supervisor (`twbs_sup`) with the server and the
example users API. The settings come from the `twbs` application
environment: the defaults are in `src/twbs.app.src`, and
`config/sys.config` overrides them.

```powershell
$env:TWBS_API_TOKENS = "pick-a-long-random-token"
rebar3 shell
```

Then:

```powershell
curl.exe -H "Authorization: Bearer pick-a-long-random-token" http://localhost:8080/api/users
```

Everything under `/api` needs a token. They come from `TWBS_API_TOKENS`
(comma-separated) and from `data/api_tokens` (one per line; blank lines
and lines starting with `#` are skipped). Without either, every `/api`
request gets 401. The file is read at start and again by
`twbs_app:reload()`, so tokens can change without a restart. Run it from
the project folder, as relative paths (certificates, `log`, `data`) are
taken from there.

## Handlers

A handler is a module with `handle/1`. It gets the request as a map and
returns `{Status, Headers, Body}`:

```erlang
-module(hello).

-export([handle/1]).

handle(#{method := 'GET', path_info := [Name]})
->
	{200, [{"Content-Type", "text/plain"}], ["Hello, ", Name, "!\n"]}
;
handle(_Req) -> {404, [{"Content-Type", "text/plain"}], <<"Not found\n">>}.
```

```erlang
twbs:add_route("/hello", hello).    % GET /hello/Ada -> Hello, Ada!
```

A route covers its path and everything under it. The rest of the path
comes in `path_info`, already decoded. A route can have parameters:
`/users/:id/posts` matches `/users/7/posts`, and the handler finds
`#{<<"id">> => <<"7">>}` in `bindings`. Of the routes that fit, the longest
wins, and of two as long, the one with more literal segments (`/users/me`
beats `/users/:id`). The request map holds:

| Key | Example |
|---|---|
| `method` | `'GET'`, `'POST'`, ... (HEAD arrives as `'GET'`) |
| `scheme` | `http` or `https` |
| `path` | `<<"/hello/Ada">>`, as sent |
| `path_info` | `[<<"Ada">>]` |
| `query`, `query_string` | `[{<<"q">>, <<"x">>}]`, `<<"q=x">>` |
| `headers` | `[{<<"content-type">>, <<"...">>}]`, names in lower case |
| `body` | `<<"...">>` |
| `peer`, `client` | the socket's address; `client` is the real client behind a trusted proxy |
| `version` | `{1, 1}` |
| `params`, `json` | after OpenAPI validation: checked parameters, decoded JSON body |
| `form`, `parts` | after OpenAPI validation of form data: the fields, and the parts |
| `body_file` | for uploads over `max_body`: the file the body is in |
| `bindings` | the route's `:name` segments |
| `request_id` | a trusted proxy's `X-Request-Id` if it is sane, else a new one; also sent back |
| `session`, `csrf_token` | with the `session` and `csrf` options |

A handler that crashes, returns something else, or takes longer than
`handler_timeout` gets the client a 500 or 504, and the error is logged.
`Content-Length`, `Transfer-Encoding` and `Connection` are twbs's to send,
as only it knows how the body goes out; a handler's copies are dropped,
but a handler's `Connection: close` still closes the connection after
the answer. A handler's `Date` or `Server` replaces twbs's, and a 205
goes out without its body.
Routes can also be given at start: `twbs:start(#{routes => [{"/hello", hello}]})`.

`src/users_api.erl` is a complete REST example: users stored in DETS, with
paging, validation, 409 for an email that's already taken, and an OpenAPI
description.

### Streaming and Server-Sent Events

Return `{stream, fun produce/1}` as the body. Once the head has gone out,
`produce(Stream)` runs in the connection's process and sends the body a
piece at a time:

```erlang
handle(#{path_info := [<<"count">>]}) -> {200, [{"Content-Type", "text/plain"}], {stream, fun count/1}}.

count(Stream)
->
	[ok = twbs:send_chunk(Stream, [integer_to_list(N), "\n"]) || N <- lists:seq(1, 10)],
	ok
.
```

For Server-Sent Events, return `twbs:sse(fun produce/1)` and send events with
`twbs:send_event(Stream, #{event => "tick", data => "..."})`. When the
server stops, a waiting producer gets the message `{twbs, stopping}`, and a
polling one can ask `twbs:stopping()`. Either way it should return then.

When a stream has sent nothing for 15 seconds, twbs sends a comment line
(`: ping`) itself, so proxies don't cut it off for being quiet, and a
client that has gone is noticed within about two of those. Its producer
then gets `{twbs, stopping}` too, while the server runs on.
`twbs:sse(fun produce/1, #{heartbeat => 5000})` changes the interval, and
`false` turns the comment lines off.

### WebSockets

Return `twbs_ws:upgrade(Req, CallbackModule, Arg)`. The callback module
implements `init/1`, `handle_frame/2`, `handle_info/2` and, optionally,
`terminate/2`. Each returns `{ok, State}`, `{reply, Frames, State}` or
`{stop, State}`. Other processes reach the client by sending the
connection process a message, which `handle_info/2` turns into a reply. See
`src/twbs_ws.erl` for the options: message size, ping interval, and allowed
origins. The message size (`max_frame`, 1 MB) covers a message's
fragments together, each counting 64 bytes on top of its payload, so a
client can't hold memory with endless empty fragments.

By default a browser may open a WebSocket only from a page on the same
host (`origins => same_host`); other sites get 403, so they can't open one
with your users' cookies. `origins => ["https://app.example.com"]` allows
just those, and `any` allows all.

### Uploads

Bodies up to `max_body` (1 MB) arrive in `body`. Bigger ones, up to
`max_upload`, are only read once the request has passed the rate limit and
auth. They are then written to a file in `upload_dir`, which the handler
gets as `body_file`. `twbs_multipart:parse(Req)` reads form data from
either kind. Move or read the files in `handle/1`, because they are deleted
once it answers.

### Cookies, sessions and CSRF

`twbs_cookie` reads cookies and builds `Set-Cookie` headers, with
`HttpOnly`, `SameSite=Lax` and `Path=/` unless you say otherwise:

```erlang
Theme = twbs_cookie:get(<<"theme">>, Req, <<"light">>),
{200, [twbs_cookie:set("theme", "dark", #{max_age => 31536000}) | Headers], Body}
```

Sessions live in a cookie signed with HMAC-SHA256, so the server stores
nothing and they survive restarts. They need a `secret` of at least 32
bytes, which is best kept out of your files:

```erlang
twbs:start(#{secret => {env, "TWBS_SECRET"}, session => #{max_age => 86400}, csrf => true}).
```

```erlang
Session = twbs_session:get(Req),
twbs_session:put(Req, Session#{<<"user">> => 42}, {200, Headers, Body})
```

A session is signed, not encrypted: the browser can read it but not change
it. Nothing is stored on the server, so logging out (`twbs_session:clear/2`)
removes the cookie from that browser but can't revoke a copy of it: a
copied cookie works until `max_age` runs out. Keep `max_age` short for
sessions that matter; changing `secret` ends every session at once.

Over HTTPS the cookies are named `__Host-twbs_session` and
`__Host-twbs_csrf`, which browsers accept only from this exact host over
HTTPS, so a sibling subdomain can't plant them. The CSRF token a page gets
is masked differently in every response, so gzip can't leak it (BREACH).

With `csrf => true`, every request has a `csrf_token`. Put it in a form's
hidden `_csrf` field, or send it in an `X-CSRF-Token` header. A POST, PUT,
PATCH or DELETE that carries cookies without the right token gets 403,
unless it carries a Bearer token in `Authorization` (Basic credentials
don't count: browsers send those by themselves). See
`src/twbs_session.erl` and `src/twbs_csrf.erl`.

### Content Security Policy

The `csp` option tells browsers what your pages may load and run, so a
script that someone manages to get into a page doesn't run:

```erlang
twbs:start(#{csp => "default-src 'self'; img-src 'self' data:"}).
```

It is off by default, because only you know what your pages use:
`default-src 'self'` also blocks inline scripts and styles, and anything
from a CDN. Try a policy with `{report_only, Policy}` first. That blocks
nothing, and the browser's console shows what would have been blocked:

```erlang
twbs:reconfigure(#{csp => {report_only, "default-src 'self'"}}).
```

The policy goes on every response, static files included. twbs adds
`frame-ancestors 'none'` to it, so other sites can't show your pages in a
frame, unless the policy has its own `frame-ancestors` or
`security_headers` is off. A handler that sends its own
`Content-Security-Policy` replaces the policy for that answer, and `/docs`
always has its own, which lets Swagger UI run.

### Permissions Policy

The `permissions_policy` option turns off browser features your site
doesn't use, so neither a script that got into a page nor a frame in it
can ask for them:

```erlang
twbs:start(#{permissions_policy => "camera=(), microphone=(), geolocation=(self)"}).
```

`()` allows nobody, `(self)` only your own pages, and
`(self "https://maps.example")` that site's frames too. Features you don't
name keep the browser's default. twbs checks the syntax at start, because
browsers ignore the whole header when one part is malformed, but not the
features' names, which differ between browsers. A handler that sends its
own `Permissions-Policy` replaces it for that answer.

### Cross-origin isolation

Three options keep other sites apart from yours in the browser. They are
off by default, because each can break something a site relies on:

| Option | Header | Values | Can break |
|---|---|---|---|
| `coop` | Cross-Origin-Opener-Policy | `same_origin`, `same_origin_allow_popups`, `noopener_allow_popups` | sign-in and payment popups that report back to the page |
| `corp` | Cross-Origin-Resource-Policy | `same_origin`, `same_site`, `cross_origin` | other sites that embed your images or scripts |
| `coep` | Cross-Origin-Embedder-Policy | `require_corp`, `credentialless` | images, scripts and frames from other sites |

Most sites can use the first two:

```erlang
twbs:start(#{coop => same_origin, corp => same_origin}).
```

Add `coep => require_corp` only for pages that need `SharedArrayBuffer`,
such as WebAssembly with threads. Together with `coop => same_origin` it
makes them cross-origin isolated, over HTTPS or on localhost;
`crossOriginIsolated` in the browser's console is then `true`. The headers
go on every response, and a handler that sends one of them itself replaces
it for that answer.

### Middleware

Your own steps in the pipeline, for example tracing, your own auth, or
headers on every answer:

```erlang
-module(powered_by).
-behaviour(twbs_middleware).
-export([response/3]).

response(_Req, {Status, Headers, Body}, _Opts) -> {Status, [{"X-Powered-By", "twbs"} | Headers], Body}.
```

```erlang
twbs:start(#{middleware => [powered_by, {my_auth, #{realm => "admin"}}]}).
```

`request(Req, Opts)` returns `{continue, Req}` or `{stop, Response}`, and
`response(Req, Response, Opts)` returns the response. Headers from
handlers and middleware must not contain line breaks: such an answer
becomes a 500, so user input copied into a header can't add headers of
its own. Requests pass
through the middleware in order and answers come back in reverse. They
run before auth, so a middleware that rewrites the path can't get round
an auth prefix. See `src/twbs_middleware.erl`.

### Virtual hosts

```erlang
twbs:start(#{hosts => #{
	"api.example.com" => #{routes => [{"/v1", api_v1}], auth => [{"/", {env, "API_TOKENS"}}]},
	"*.example.com" => #{docroot => "sites/www"}}}).
```

A request whose `Host` matches an entry uses that entry's `routes`,
`docroot`, `auth` and `cache_control`. An exact name wins over a `*.`
pattern, and a longer pattern over a shorter one. Anything an entry leaves
out, and every other host, uses the top-level options. `twbs:add_route/3`
and `twbs:routes/1` take a host.

## OpenAPI

A handler that exports `openapi/0` describes its paths, relative to its
route:

```erlang
openapi()
->
	#{
		paths => #{
			<<"/{name}">> => #{
				get => #{
					parameters => [#{name => name, in => path, required => true, schema => #{type => string}}],
					responses => #{200 => #{description => <<"A greeting">>}}}}}}
.
```

twbs puts the descriptions together at `/openapi.json`, and `/docs` shows
them in Swagger UI. With `validate` on (the default), requests are checked
against the description before the handler sees them, and get 400, 415
or 422 when they don't fit. That covers JSON bodies and
`multipart/form-data`: the form's fields are checked as an object, with
text turned into the type each property wants (`"3"` becomes `3` for an
integer), and a file counting as its filename. With `validate_responses`,
answers that don't match are logged. Integers in a JSON body, a form
or a query string may have at most 1000 digits; a longer one gets 400
before any CPU is spent on it. An answer lists at most 50 problems, the
last detail saying so when there were more, and checking stops about
there, so a body of many bad items costs no more than a few. The
details are in `src/twbs_validate.erl`.

`/openapi.json` and `/docs` follow `auth` like any other path, so an
`auth` prefix of `"/"` hides the API description from anyone without a
token. Swagger UI fetches `/openapi.json` without one, so in that case
`/docs` shows an error in a browser; use `openapi => false` if you don't
want either page. `/healthz` stays open.

## HTTPS

```erlang
twbs:start(#{https => #{certfile => "certs/localhost-cert.pem", keyfile => "certs/localhost-key.pem"}}).
```

This serves HTTPS on 8443 next to HTTP on 8080. Add `redirect => true` to
send plain HTTP to HTTPS, or `port => false` for HTTPS only. For a local
certificate your browser trusts, [mkcert](https://github.com/FiloSottile/mkcert)
works well:

```powershell
mkcert -cert-file certs/localhost-cert.pem -key-file certs/localhost-key.pem localhost 127.0.0.1 ::1
```

`certs/*.pem` is kept out of git. After a certificate renewal, new
connections pick up the new files within 30 seconds, or straight away
with `twbs:reload_certificates()`.

twbs speaks TLS 1.3 and 1.2. TLS 1.2 is limited to ECDHE with AES-GCM or
ChaCha20, so every connection has forward secrecy; the CCM_8 suites,
meant for small devices, are left out of both. The server's order of
suites wins over the client's, and clients can't ask to renegotiate.

## Options

`twbs:start(Options)` takes a map, and every key is optional. The same keys
go in `config/sys.config`.

| Option | Default | |
|---|---|---|
| `port` | `8080` | plain HTTP port; `false` for HTTPS only |
| `ip` | `loopback` | `any`, or an address |
| `docroot` | `priv/www` | static files |
| `https` | none | `#{port, certfile, keyfile, cacertfile, password}` |
| `redirect` | `false` | send HTTP to HTTPS |
| `routes` | `[]` | `[{"/path", Module}]` |
| `auth` | `[]` | `[{"/api", ["token"]}]`, `[{"/api", {env, "VAR"}}]` (comma-separated), `[{"/api", {file, "data/api_tokens"}}]` (one per line, `#` comments), or a list mixing them |
| `cors` | `false` | `#{origins => any \| ["https://app.example"], max_age => 600}` |
| `openapi` | twbs, 0.1.0 | `#{title, version, description}`, or `false` for no `/openapi.json` and `/docs` |
| `validate` | `true` | check requests against OpenAPI |
| `validate_responses` | `false` | log answers that don't match OpenAPI |
| `security_headers` | `true` | nosniff, frame options, referrer policy |
| `csp` | `false` | Content-Security-Policy: `"default-src 'self'"`, or `{report_only, Policy}` to try one out |
| `coop`, `coep`, `corp` | `false` | cross-origin isolation, e.g. `coop => same_origin`; see [above](#cross-origin-isolation) |
| `permissions_policy` | `false` | Permissions-Policy: `"camera=(), geolocation=(self)"` |
| `hsts` | `false` | Strict-Transport-Security max-age, in seconds |
| `compress` | `true` | gzip handler answers of 1 KB or more in a text type |
| `trusted_proxies` | `[]` | proxies whose X-Forwarded-For/-Proto are believed |
| `rate_limit` | `false` | `#{requests => 600, per => 60, auth_failures => 10}`; a lockout after `auth_failures` is logged |
| `max_connections` | `1024` | open at once, in all |
| `acceptors` | `10` | processes accepting connections on each port |
| `hosts` | `#{}` | virtual hosts, each with its own `routes`, `docroot`, `auth`, `cache_control` |
| `middleware` | `[]` | `[Module \| {Module, Opts}]` |
| `secret` | none | at least 32 bytes, or `{env, "VAR"}`; signs sessions and CSRF tokens |
| `session` | `false` | `#{cookie, max_age, secure, same_site, path}` |
| `csrf` | `false` | CSRF tokens for cookie-based pages |
| `file_cache` | `1000` | ms a static file's lookup (and a small file's contents) is trusted before the disk is checked again; `0` checks every time. Text files of 1 KB to 1 MB are gzipped once per version and kept, up to 32 MB in all |
| `cache_control` | `[]` | `[{"/assets/", 31536000}, {"*.woff2", "public, max-age=60"}]` for static files; others get `no-cache` |
| `log_format` | `text` | `json` for one JSON object per log line |
| `console_requests` | `auto` | request lines on the console as well; `auto` shows them only without `access_log` |
| `health` | `true` | `/healthz` |
| `metrics` | `false` | `/metrics` |
| `access_log` | `false` | a file, rotated at 10 MB |
| `upload_dir` | the user's cache folder (`~/.cache/twbs/uploads`, `%LOCALAPPDATA%\twbs\Cache\uploads`) | where large uploads go; on Linux and macOS it must be a real folder you own, and is set to mode 0700 |
| `limits` | see below | sizes and time limits |

`limits` changes only the keys you give: `max_body` (1 MB), `max_upload`
(1 MB, so large uploads are off until you raise it),
`max_client_connections` (64), `max_header_size` (32 KB), `max_headers`
(100), `idle_timeout` (30 s), `header_timeout` (10 s), `body_timeout`
(60 s), `drain_timeout` (3 s), `handler_timeout` (30 s) and `send_timeout`
(30 s, how long one write may wait on a client that doesn't read). Times are in
milliseconds.

A wrong option is caught at start: `{error, {bad_option, Key}}`,
`{error, {unknown_option, Key}}` and so on.

Options can change while the server runs:

```erlang
twbs:reconfigure(#{rate_limit => #{requests => 100, per => 60}, metrics => true}).
```

The changes are merged into the options it started with and checked the
same way. Then they apply to every connection's next request, without
closing a socket. Giving `routes` or `hosts` replaces the route table.
`port`, `ip`, `https`, `redirect` and `acceptors` need a restart. In an OTP
release, `twbs_app:reload()` applies the application environment as it
is now.

## Operations

- **Health**: `GET /healthz` answers 200 `ok`. It's never rate limited.
- **Metrics**: with `metrics => true`, `GET /metrics` gives request counts by
  status class, durations, bytes sent, 429s, handler timeouts, refused
  tokens and lockouts, and open connections, in Prometheus format. If the server is open to the network,
  put `/metrics` under an `auth` prefix.
- **Logs**: messages go through `logger`, domain `[twbs]`. Each request is
  one line in domain `[twbs, access]`, which `access_log` writes to a file:
  text, or JSON with `log_format => json`. With `access_log` set, request
  lines stay off the console, where printing them is a good part of what
  a small request costs; `console_requests => true` shows them there too.
  Every request has an ID, sent
  back as `X-Request-Id` and in its log line. In text lines, quotes and
  backslashes from the client get a backslash and control characters are
  written as `\xHH`, so a request can't forge fields or send escape codes
  to a terminal.
- **Events**: `twbs_events:attach/4` hands you request start and stop,
  handler crashes and timeouts, rate limits, refused tokens, lockouts and
  refused connections, the way the telemetry library does (`/metrics` is
  built on them):

  ```erlang
  twbs_events:attach(slow_requests, [[twbs, request, stop]], fun my_mod:handle_event/4, #{}).
  ```
- **Stopping**: `twbs:stop()` stops accepting connections, gives requests
  in progress `drain_timeout` to finish, and closes WebSockets with code
  1001. A connection opened just before, whose request is still on its
  way, is answered too; one that has sent nothing for a second is closed.
- **Reloading code**: the server is a `gen_server`, so loading a new
  version of a module takes effect without a restart.

### Behind a reverse proxy

Listen on loopback, and tell twbs which proxy to trust:

```erlang
twbs:start(#{trusted_proxies => [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]}).
```

From those addresses, the client comes from `X-Forwarded-For` and the
scheme from `X-Forwarded-Proto`, each read from the right: the client is
the right-most address that isn't a trusted proxy, and the scheme is the
value the proxy it reached added, so whatever the client put on the left
of either header is ignored. From any other address, both headers are
ignored. Rate limits then count the real clients, and the proxy's own
connections don't count against `max_client_connections`.

## Development

Every test suite, then the type check. The first Dialyzer run builds its
PLTs, which takes a few minutes:

```powershell
rebar3 eunit
```

```powershell
rebar3 dialyzer
```

The tests use ports 8099 and 8499, never 8080, so a server you have
running is left alone. Once they finish, `twbs_test_cleanup` removes the
`twbs_test_*` folders they made in the temp folder. One suite on its own:
`rebar3 eunit --module=twbs_http_tests`.

`twbs_fuzz_tests` is part of the suite. It sends mutated HTTP requests and
WebSocket frames to a running server, and feeds mutated form data and
random JSON to the parsers. The server must always answer with a status
line or close, without logging a crash. Each run starts from a seed, so a
failure can be repeated. For a longer hunt with another seed:

```powershell
$env:TWBS_FUZZ_SEED = "7"; $env:TWBS_FUZZ_RUNS = "5000"
rebar3 eunit --module=twbs_fuzz_tests
```

### Documentation

HTML documentation of every module, with this README as its first page:

```powershell
rebar3 ex_doc
```

Then open `doc/index.html`. It is built from the `-moduledoc` and `-doc`
attributes in `src/`, in Markdown, so a module's documentation is the text
at its top and a function's is the text above its `-spec`. The first run
fetches the `rebar3_ex_doc` plugin from Hex; it brings ExDoc with it, so
Elixir isn't needed. The sidebar groups the modules (see `ex_doc` in
`rebar.config`), with the internals last.

### Load and soak tests

`twbs_load` measures throughput and latency for each kind of request
(static files, handlers, gzip, new connections, 404s, WebSockets), and what
an idle connection costs. It isn't an EUnit suite, so it runs on the code
compiled for the tests, in `_build/test` (`rebar3 eunit` leaves it there
too):

```powershell
rebar3 as test compile
```

```powershell
erl +Q 65536 -noshell -pa _build/test/lib/twbs/ebin -pa _build/test/lib/twbs/test -eval "twbs_load:run(), halt()"
```

`twbs_load:soak(#{minutes => 30})` runs mixed traffic for a long time,
including requests that give up halfway. Each minute it prints memory,
processes, ports and connections, and at the end it checks they all came
back down. The clients run in the same VM as the server, so the numbers
are a floor. Use them to compare one version of twbs with the next on the
same machine. `+Q` gives the VM room for both ends of thousands of idle
connections.

### CI

`.github/workflows/ci.yml` runs every suite, Dialyzer and a release build
with rebar3 on Ubuntu, Windows and macOS with OTP 27 and 28 for every push
and pull request. On Linux it also starts the release and checks
`/healthz`, and on Ubuntu with OTP 28 it runs a short load test, for
numbers from a quiet machine, and builds the documentation. Another job runs a Windows release with `start.cmd`, then
installs, updates and removes the Windows service with the scripts in
`scripts/windows`, and a third installs the systemd service on Ubuntu,
restarts it, kills it to check systemd brings it back, installs it again
and removes it, with the scripts in `scripts/linux`.

```
src/          twbs (the API and the server process) and its parts:
                twbs_acceptor, twbs_conn       accepting and reading requests
                twbs_router, twbs_http         routing and answering
                twbs_static, twbs_openapi      static files, /openapi.json, /docs
                twbs_auth, twbs_limits, twbs_cors
                twbs_validate                  OpenAPI checks
                twbs_ws, twbs_multipart        WebSockets, form data
                twbs_cookie, twbs_session, twbs_csrf
                twbs_middleware, twbs_events, twbs_metrics, twbs_log, twbs_text
              the OTP application and supervisor (twbs_app, twbs_sup), and
              the examples (users_api, twbs_demo)
include/      twbs.hrl, the macros twbs's modules share
test/         EUnit suites (*_tests), their helpers, and twbs_load (load
              and soak tests)
.github/      the CI workflow
rebar.config  the rebar3 build and release
DESIGN.md     how twbs is built inside
config/       sys.config, an example configuration, and vm.args
scripts/      the service scripts for Linux and Windows, and start.cmd
priv/www/     static files served by default
_build/       rebar3's build output (not in git)
doc/          the HTML documentation, from rebar3 ex_doc (not in git)
```
