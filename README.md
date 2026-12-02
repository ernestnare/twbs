# twbs

A small HTTP/1.1 and HTTPS web server in plain Erlang/OTP, with no
dependencies outside OTP. It serves static files and routes requests to
handler modules you write. It also comes with:

- **REST and OpenAPI**: an OpenAPI 3.1 description built from your
  handlers, served at `/openapi.json` with Swagger UI at `/docs`.
  Requests can be checked against the description, and so can handlers'
  answers.
- **Security**: bearer-token auth, CORS, security headers, HSTS, rate
  limits (failed logins included), per-client connection limits, and
  support for running behind a reverse proxy.
- **Streaming**: chunked responses, Server-Sent Events, WebSockets, and
  large uploads written to disk, with `multipart/form-data` parsing.
- **Operations**: `/healthz`, `/metrics` for Prometheus, an access log,
  certificate reload without a restart, a graceful stop, and an OTP
  application with a supervisor.

There's no HTTP/2: put nginx or Caddy in front if you need it (see
[Behind a reverse proxy](#behind-a-reverse-proxy)).

## Requirements

Erlang/OTP 28. Everything is tested on Windows 11, and nothing in the code
is Windows-only.

## Quick start

Build from the project folder:

```powershell
cd home/makefile; erl -pa ../../ebin -make; cd ../..
```

Start a shell with the compiled code and run the server:

```powershell
erl -pa ebin
```

```erlang
1> twbs:start().
twbs listening on http://127.0.0.1:8080/
twbs listening on http://[::1]:8080/
twbs serving c:/.../www
{ok,<0.90.0>}
2> twbs:add_route("/demo", twbs_demo).
ok
```

Open http://localhost:8080/ for the files in `www/`, and
http://localhost:8080/demo for the example handler. `twbs:stop()` stops
the server.

By default it listens on loopback only. `twbs:start(#{ip => any})` opens it
to the network.

## Running it as an application

`twbs_app` starts a supervisor (`twbs_sup`) with the server and the
example users API. The settings come from the `twbs` application
environment: the defaults are in `ebin/twbs.app`, and
`config/sys.config` overrides them.

```powershell
$env:TWBS_API_TOKENS = "pick-a-long-random-token"
erl -pa ebin -config config/sys -eval "application:ensure_all_started(twbs)"
```

Then:

```powershell
curl.exe -H "Authorization: Bearer pick-a-long-random-token" http://localhost:8080/api/users
```

Everything under `/api` needs that token. Without `TWBS_API_TOKENS`, every
`/api` request gets 401. Run it from the project folder, as relative paths
(certificates, `www`, `log`, `data`) are taken from there.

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
comes in `path_info`, already decoded. The request map holds:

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

A handler that crashes, returns something else, or takes longer than
`handler_timeout` gets the client a 500 or 504, and the error is logged.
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

### WebSockets

Return `twbs_ws:upgrade(Req, CallbackModule, Arg)`. The callback module
implements `init/1`, `handle_frame/2`, `handle_info/2` and, optionally,
`terminate/2`. Each returns `{ok, State}`, `{reply, Frames, State}` or
`{stop, State}`. Other processes reach the client by sending the
connection process a message, which `handle_info/2` turns into a reply. See
`src/twbs_ws.erl` for the options: message size, ping interval, and allowed
origins.

### Uploads

Bodies up to `max_body` (1 MB) arrive in `body`. Bigger ones, up to
`max_upload`, are only read once the request has passed the rate limit and
auth. They are then written to a file in `upload_dir`, which the handler
gets as `body_file`. `twbs_multipart:parse(Req)` reads form data from
either kind. Move or read the files in `handle/1`, because they are deleted
once it answers.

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
integer), and a file counting as its filename. With `validate_responses`, answers that don't
match are logged. The details are in `src/twbs_validate.erl`.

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

## Options

`twbs:start(Options)` takes a map, and every key is optional. The same keys
go in `config/sys.config`.

| Option | Default | |
|---|---|---|
| `port` | `8080` | plain HTTP port; `false` for HTTPS only |
| `ip` | `loopback` | `any`, or an address |
| `docroot` | `www` | static files |
| `https` | none | `#{port, certfile, keyfile, cacertfile, password}` |
| `redirect` | `false` | send HTTP to HTTPS |
| `routes` | `[]` | `[{"/path", Module}]` |
| `auth` | `[]` | `[{"/api", ["token"]}]` or `[{"/api", {env, "VAR"}}]` |
| `cors` | `false` | `#{origins => any \| ["https://app.example"], max_age => 600}` |
| `openapi` | twbs, 0.1.0 | `#{title, version, description}`, or `false` for no `/openapi.json` and `/docs` |
| `validate` | `true` | check requests against OpenAPI |
| `validate_responses` | `false` | log answers that don't match OpenAPI |
| `security_headers` | `true` | nosniff, frame options, referrer policy |
| `hsts` | `false` | Strict-Transport-Security max-age, in seconds |
| `compress` | `true` | gzip handler answers of 1 KB or more in a text type |
| `trusted_proxies` | `[]` | proxies whose X-Forwarded-For/-Proto are believed |
| `rate_limit` | `false` | `#{requests => 600, per => 60, auth_failures => 10}` |
| `max_connections` | `1024` | open at once, in all |
| `health` | `true` | `/healthz` |
| `metrics` | `false` | `/metrics` |
| `access_log` | `false` | a file, rotated at 10 MB |
| `upload_dir` | temp folder `/twbs_uploads` | where large uploads go |
| `limits` | see below | sizes and time limits |

`limits` changes only the keys you give: `max_body` (1 MB), `max_upload`
(1 MB, so large uploads are off until you raise it),
`max_client_connections` (64), `max_header_size` (32 KB), `max_headers`
(100), `idle_timeout` (30 s), `header_timeout` (10 s), `body_timeout`
(60 s), `drain_timeout` (3 s) and `handler_timeout` (30 s). Times are in
milliseconds.

A wrong option is caught at start: `{error, {bad_option, Key}}`,
`{error, {unknown_option, Key}}` and so on.

## Operations

- **Health**: `GET /healthz` answers 200 `ok`. It's never rate limited.
- **Metrics**: with `metrics => true`, `GET /metrics` gives request counts by
  status class, durations, bytes sent, 429s, handler timeouts and open
  connections, in Prometheus format. If the server is open to the network,
  put `/metrics` under an `auth` prefix.
- **Logs**: messages go through `logger`, domain `[twbs]`. Each request is
  one line in domain `[twbs, access]`, which `access_log` writes to a file.
- **Stopping**: `twbs:stop()` stops accepting connections, gives requests
  in progress `drain_timeout` to finish, and closes WebSockets with code
  1001.
- **Reloading code**: the server is a `gen_server`, so loading a new
  version of a module takes effect without a restart.

### Behind a reverse proxy

Listen on loopback, and tell twbs which proxy to trust:

```erlang
twbs:start(#{trusted_proxies => [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]}).
```

From those addresses, the client comes from `X-Forwarded-For` and the
scheme from `X-Forwarded-Proto`. From any other address, both headers are
ignored. Rate limits then count the real clients, and the proxy's own
connections don't count against `max_client_connections`.

## Development

Tests, a build and a Dialyzer run in one go. The first Dialyzer run builds
`.dialyzer.plt`, which takes a few minutes:

```powershell
erl -noshell -pa ebin -pa test -eval "twbs_dev:check()"
```

It exits with 0 only when all three pass. In a shell started with
`erl -pa ebin -pa test`, use `twbs_dev:build()`, `twbs_dev:test()` and
`twbs_dev:dialyzer()` one at a time. The tests use ports 8099 and 8499,
never 8080, so a server you have running is left alone.

`twbs_fuzz_tests` is part of the suite. It sends mutated HTTP requests and
WebSocket frames to a running server, and feeds mutated form data and
random JSON to the parsers. The server must always answer with a status
line or close, without logging a crash. Each run starts from a seed, so a
failure can be repeated. For a longer hunt with another seed:

```powershell
$env:TWBS_FUZZ_SEED = "7"; $env:TWBS_FUZZ_RUNS = "5000"
erl -noshell -pa ebin -pa test -eval "eunit:test(twbs_fuzz_tests), halt()"
```

```
src/          the server (twbs, twbs_ws, twbs_multipart, twbs_metrics,
              twbs_validate, twbs_text), the OTP application and
              supervisor, and the examples (users_api, twbs_demo)
test/         EUnit suites (*_tests), their helpers, and twbs_dev
ebin/         compiled code; twbs.app is written by hand and kept in git
config/       sys.config, an example configuration
home/makefile the Emakefile
www/          static files served by default
```
