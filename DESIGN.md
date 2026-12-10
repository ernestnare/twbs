# twbs: technical design

How twbs is built: its processes, the state they share, the path a
request takes, and why it is built that way. The README says how to use
it; each module's documentation (`rebar3 ex_doc`) has the details of its
part.

## Goals

- **Plain OTP.** No dependencies outside Erlang/OTP 27 or later: HTTP
  parsing comes from the VM (`erlang:decode_packet/3`), TLS from `ssl`, JSON
  from `json`.
- **One process per connection.** A slow, broken or hostile client holds
  up only its own process.
- **Requests never queue behind a central process.** The `twbs`
  gen_server owns the server but no request passes through it.
- **Safe by default.** Loopback only, limits on everything a client
  controls, security headers on, and paths checked so a client can't get
  round auth or out of the document root.
- **Changes without a restart.** Options, routes and certificates change
  while connections stay open; code reloads like any OTP application's.

Not goals: HTTP/2 or HTTP/3 (put a reverse proxy in front), more than one
server per VM, and limits shared between nodes.

## Modules

| Layer | Modules | What they do |
|---|---|---|
| API and server | `twbs` | the API, option checking, the gen_server |
| OTP | `twbs_app`, `twbs_sup` | application environment to options; supervisor |
| Connections | `twbs_acceptor`, `twbs_conn` | accepting, connection limits, reading requests, keep-alive |
| Routing | `twbs_router` | the request pipeline, routes, uploads, handler workers |
| Answers | `twbs_http`, `twbs_static` | writing responses, error pages, streams; static files and gzip |
| Policies | `twbs_auth`, `twbs_limits`, `twbs_cors` | bearer tokens, rate limits, CORS |
| Description | `twbs_openapi`, `twbs_validate` | `/openapi.json`, `/docs`, `/healthz`, `/metrics`; request and response checks |
| For handlers | `twbs_cookie`, `twbs_session`, `twbs_csrf`, `twbs_multipart`, `twbs_ws`, `twbs_middleware` | cookies, sessions, CSRF, form data, WebSockets, the middleware behaviour |
| Monitoring | `twbs_events`, `twbs_metrics`, `twbs_log` | events, Prometheus counters, the log formatter |
| Helpers | `twbs_text` | ASCII-only text functions for client bytes |
| Examples | `twbs_demo`, `users_api` | a page handler and a REST API |

`include/twbs.hrl` holds the macros they share: defaults, limits, table
names and cache sizes.

## Processes

```text
twbs_sup (one_for_one, optional)
├── users_api            gen_server owning the example's DETS file
└── twbs                 gen_server: listen sockets, route table, options
    ├── acceptor × N     per listen socket (acceptors option, default 10), linked
    ...
connection               one per client connection, not linked
├── handler worker       one per handler call, linked, killed after handler_timeout
└── SSE writer           one per Server-Sent Events stream with heartbeats
```

- **`twbs`** opens the listen sockets, starts the acceptors, creates the
  ETS tables, writes the route table, and answers `add_route`,
  `remove_route`, `routes`, `reconfigure` and `reload_certificates`. It
  traps exits: a supervisor's shutdown reaches `terminate/2`, and an
  acceptor that dies arrives as a message and is started again. An
  acceptor that ends normally means its listen socket closed, and the
  server stops.
- **Acceptors** loop on `gen_tcp:accept/1` or `ssl:transport_accept/1`.
  Several per socket keep a burst of new connections from queueing behind
  one. An acceptor checks the connection limits, starts the connection's
  process and hands it the socket; it never reads from the socket itself,
  and the TLS handshake happens in the connection's process.
- **Connection processes** are spawned, not linked: a crash ends one
  connection and nothing else. Each one takes itself off the connection
  table in an `after` clause, whatever way it ends.
- **Handler workers** run `Module:handle/1`, so `handler_timeout` can be
  enforced: when it runs out, the connection unlinks the worker, kills
  it, and answers 504. A crash in the worker is caught and becomes a 500.
- **SSE writers** are a stream's only writer: the producer's events and
  the heartbeat comment lines go through them, so a comment can't land in
  the middle of an event.
- **WebSockets** run their callback module in the connection's process
  after the upgrade, as do stream producers.

## Shared state

Connection processes read what they need without asking the server.

**persistent_term**, read for every request without copying:

| Key | Holds | Written |
|---|---|---|
| `{twbs, listener, Scheme, Port}` | the listener's context: the options a connection needs | at start and by `reconfigure/1` |
| `twbs_session` keys | the session secret and settings, out of the options and crash reports | at start |
| `{twbs_validate, Module}` | a handler's decoded OpenAPI description, with the module's MD5 | on first use, again after a reload |
| `twbs_events` keys | the handlers attached to each event | `attach/4`, `detach/1` |
| `twbs_metrics` key | the counters for `/metrics`, kept across restarts | once per VM |

Writing a persistent_term makes every process in the VM check for
references to the old value, so only rare changes go there: starts,
`reconfigure/1`, reloads. Nothing a request does writes one.

**ETS**, all owned by the `twbs` process and deleted when it stops:

| Table | Access | Holds |
|---|---|---|
| `twbs_routes` | protected, read concurrency | `Host => [{Key, Module}]`, best first; only the server writes it |
| `twbs_connections` | public, write concurrency | `{Pid, idle \| busy, Client}` for every open connection |
| `twbs_rates` | public, write concurrency | request and failed-login counters per client per window |
| `twbs_files` | public | static file lookups, and the contents of files up to 32 KB |
| `twbs_gzips` | public | gzipped static files, up to 32 MB |

The two caches are separate so that a flood of 404s filling the lookups
can't throw out the gzipped files. Each starts over when full (1024
entries, 32 MB): simpler than tracking the oldest entry, and the busy
files come straight back.

## A request's life

1. **Accept.** An acceptor accepts the connection and finds the client:
   its address, or its IPv6 /64, or nobody for a trusted proxy. Over
   `max_connections` or `max_client_connections`, a plain HTTP client gets
   a short 503 with `Retry-After: 1` from a process of its own, and a TLS
   client is closed, as answering would take a whole handshake. Before
   refusing, the acceptor drops entries of processes that are gone, in
   case one was killed outright.
2. **Hand-off.** The acceptor spawns the connection process, enters it as
   idle in `twbs_connections`, gives it the socket and sends `{go, Sock}`.
3. **TLS.** For HTTPS, the connection process runs the handshake, with a
   10 s limit. TLS 1.2 and 1.3; ALPN offers `http/1.1` only. TLS 1.2 only
   with ECDHE and AES-GCM or ChaCha20, no CCM_8 suites, the server's order
   winning, and no renegotiation (RFC 9846).
4. **Read.** The VM's HTTP parser reads the request line and headers,
   within `header_timeout` and `max_header_size`. The socket stays raw: a
   head that arrives at once takes one read and is parsed in memory, and
   bytes read past it (a body, or the next request from a client that
   pipelines) are kept for the next read. Each read gets only the
   time left until an absolute deadline, so a client can't stretch a
   request by sending a byte at a time. A body comes in with
   `Content-Length` or chunked, up to `max_body`; a bigger one, up to
   `max_upload`, waits until the request reaches a handler. Two
   `Content-Length` or `Transfer-Encoding` headers get 400, as do a
   `Transfer-Encoding` on HTTP/1.0, a Host that isn't a host, and a header
   value with CR, LF or NUL in it (a folded line included); blanks around
   a value are trimmed. One empty line before the request line is
   skipped. HTTP/1.2 and later 1.x are read as HTTP/1.1, and other
   versions get 505. In absolute-form (`GET http://host/path`) the
   request line's host replaces the Host header. `100 Continue` goes only
   to HTTP/1.1 clients.
5. **Context.** The connection reads its listener's context again, so a
   connection that waited for this request answers it with the options as
   they are now. It marks itself busy, fills in the scheme and the client
   (from `X-Forwarded-For` and `X-Forwarded-Proto` behind a trusted proxy),
   and gives the request an id: a trusted proxy's `X-Request-Id`, else a
   new one.
6. **Dispatch** (`twbs_router:dispatch/2`). `OPTIONS *` gets 200 with
   `Allow`, and `CONNECT`, which only a proxy answers, 501. Then, in this
   order:
   1. the redirect to HTTPS, for plain HTTP when `redirect` is on;
   2. the virtual host, from the Host header;
   3. `/healthz`, before the rate limit so a health check is never limited;
   4. the rate limit;
   5. CORS preflight, before auth, as browsers send it without tokens;
   6. middleware `request/2`: sessions, then CSRF, then the user's own;
   7. auth, for the path as the middleware left it;
   8. `/metrics`, `/openapi.json`, `/docs`, after auth so an auth prefix
      covers them;
   9. a route, the longest prefix winning, then the one with more literal
      segments; else a static file.
7. **Handler.** For a route: the upload is written to a file if there is
   one, the request is checked against the handler's OpenAPI description
   (400, 415 or 422 on a mismatch), and the handler runs in a worker.
   With `validate_responses`, the worker also checks the answer, so the
   time it takes counts towards `handler_timeout`. The upload file is
   deleted after the answer, and a text answer of 1 KB or more is gzipped
   for clients that accept it.
8. **Answer.** Middleware `response/3` runs in reverse order. The
   connection adds the framing (`Content-Length` or chunked, in place of
   any `Content-Length`, `Transfer-Encoding` or `Connection` the handler
   set; a 205 loses its body), CORS
   headers, security headers, the Content-Security-Policy, the isolation
   headers (`coop`, `coep`, `corp`), the Permissions-Policy, HSTS over
   HTTPS, and `X-Request-Id`, and writes the response. Every write has
   `send_timeout`, and a client that stops reading is closed.
9. **Afterwards.** An access log report and a `[twbs, request, stop]`
   event, then the next request on the same connection, unless the client
   asked to close it, the answer was a WebSocket or a stream that ends
   with the connection (HTTP/1.0), the request brought an upload, or the
   server is stopping. A request that couldn't be read gets its error
   (400, 408, 413, 431, ...) and the connection closes. A connection
   closed while the client may still be sending drains the input for a
   moment first, so the client doesn't lose the answer to a reset.

## Static files

- **Paths.** Segments are percent-decoded and checked: no `..`, drive
  letters, backslashes or encoded slashes, and no segment ending in a dot
  or space, which Windows would drop. Hidden files and folders are
  refused, except `.well-known`.
- **No way round auth.** Every folder and file on the way down from the
  document root must be real (no symbolic links or junctions), and on
  Windows and macOS named exactly as the folder lists it. Otherwise
  `/PRIVATE` or the 8.3 name `/PRIVAT~1` would reach `www/private` past an
  auth prefix for `/private`.
- **Caching.** Each lookup's outcome is kept for `file_cache` ms (1000 by
  default), with the contents of files up to 32 KB, because every look at
  the disk costs half a millisecond or more on Windows.
- **Conditional requests.** The ETag and Last-Modified come from the
  file's size and modification time, a time in the future sent as now.
  `Cache-Control: no-cache` by default makes browsers revalidate and
  usually get a short 304; `cache_control` rules replace it per path
  prefix or extension. In the order of RFC 9110, 13.2.2: `If-Match`
  (strong comparison), else `If-Unmodified-Since`, gives 412; then
  `If-None-Match`, else `If-Modified-Since`, gives 304. Dates are read in
  all three HTTP forms.
- **Methods.** GET and HEAD; other methods HTTP defines get 405 with
  `Allow`, and ones it doesn't 501.
- **Ranges.** A single range gets 206, past the end 416; the unit's name
  is compared without case. Several ranges or an `If-Range` for an older
  version send the whole file.
- **Gzip.** Text files between 1 KB and 1 MB, compressed once per version
  of the file and kept. Bigger files are streamed in 64 KB chunks as they
  are, never read whole into memory.

## Handlers

A handler module exports `handle/1`, which takes the request map and
returns `{Status, Headers, Body}`. The body may also be:

- `{stream, Producer}`: the producer runs in the connection process and
  sends chunks with `twbs:send_chunk/2`;
- the result of `twbs:sse/1,2`: Server-Sent Events, through a writer
  process, with a comment line after 15 s of quiet;
- the result of `twbs_ws:upgrade/3,4`: a WebSocket run by a callback
  module in the connection process.

A stream producer learns the server is stopping, or that an SSE client
has gone, from the message `{twbs, stopping}` or from `twbs:stopping/0`,
and is cut off after `drain_timeout`.

Uploads over `max_body` are written to a file with a random name in
`upload_dir`, which must be the user's own folder (mode 0700 on Linux and
macOS, and not a link). `twbs_multipart` writes each file part to a file
of its own next to it. Files left by a VM that went down are removed at
start and every hour.

An optional `openapi/0` describes the handler. twbs joins the
descriptions at `/openapi.json`, with paths relative to the route, so
moving a handler moves its description. With `validate` on, each request
is checked against the operation it matches and converted (`params`,
`json`, `form`, `parts`) before the handler sees it.

## Security

- Listening on loopback by default; `ip => any` opens the network.
- TLS 1.2 and 1.3 only, every suite with forward secrecy and AEAD, chosen
  in the server's order; no renegotiation.
- Paths checked as above; uploads in a private folder with random names.
- Request smuggling refused: two lengths, `Transfer-Encoding` on
  HTTP/1.0, CR, LF or NUL in a header value, and a folded header all get
  400. Response splitting (line breaks in a handler's headers) refused,
  and the framing headers are twbs's alone.
- Bearer tokens compared as hashes, kept out of crash reports and
  `sys:get_status/1`; every refused token is an event and counted in
  `/metrics`, and `auth_failures` makes a client that keeps guessing
  get 429 even with a good token, with a warning in the log.
- Sessions in a cookie signed with HMAC-SHA256: changed cookies count as
  none. CSRF tokens are signed, sent masked with fresh random bytes on
  every page (BREACH), and checked on every unsafe method with cookies.
- `__Host-` cookie names over HTTPS, so a sibling subdomain or a network
  attacker on plain HTTP can't plant cookies.
- Security headers on every response; HSTS optional.
- A Content-Security-Policy for the whole site with `csp`, checked at
  start. Without it the policy is only `frame-ancestors 'none'`, as twbs
  can't know what the pages load. `/docs` has its own, which allows only
  Swagger UI's two scripts.
- Cross-origin isolation (COOP, COEP, CORP) optional, as each can break
  popups or embedding that a site relies on.
- A Permissions-Policy optional, its syntax checked at start, as browsers
  silently ignore a malformed one.
- WebSocket handshakes check `Origin`.
- `X-Forwarded-*` and `X-Request-Id` trusted only from `trusted_proxies`.
- Swagger UI loads from a CDN with Subresource Integrity hashes.

## Limits and overload

| Resource | Limit | Past it |
|---|---|---|
| Connections | `max_connections` (1024) | 503, or closed for TLS |
| Connections per client | `max_client_connections` (64) | the same |
| Requests per client | `rate_limit` (off by default) | 429 with `Retry-After` |
| Request line and headers | `max_header_size` (32 KB), `max_headers` (100) | 431 or 414 |
| Body | `max_body` (1 MB), `max_upload` (1 MB) | 413 |
| Waiting | `idle_timeout` (30 s), `header_timeout` (10 s), `body_timeout` (60 s) | closed, or 408 |
| Handler | `handler_timeout` (30 s) | 504 |
| Writing | `send_timeout` (30 s) per write | closed |
| Stopping | `drain_timeout` (3 s) | connections closed |

Rate windows are fixed, `per` seconds long, and counted in ETS per node;
ended windows are swept every `per` seconds.

## Configuration and live changes

- **Checking.** `twbs:start/1` checks every option and fills in defaults
  before anything opens, so a mistake is an `{error, Reason}`, not a crash
  later.
- **reconfigure/1** merges changes into the options the server started
  with, checks them the same way, and writes new listener contexts. Open
  connections pick them up at their next request. The listen sockets
  can't change: `port`, `ip`, `https`, `redirect` and `acceptors` give
  `{error, {not_reloadable, Key}}`.
- **Certificates.** `reload_certificates/0` clears `ssl`'s PEM cache, so
  new handshakes read the files again; the server also looks for changed
  files every 30 s. Only files that read as PEM are taken, so a
  half-written renewal isn't loaded.
- **The application.** `twbs_app` builds the options from the application
  environment (`sys.config`, the command line, `.app.src` defaults), and
  `twbs_app:reload/0` applies a changed environment with `reconfigure/1`.

## Stopping and code upgrades

**Stopping** (`twbs:stop/0`, `proc_lib:stop/1`, a supervisor's shutdown, or
a crash) goes through `terminate/2`:

1. close the listen sockets, so no new connections come in, and wait for
   the acceptors to end, so a connection being handed over isn't missed;
2. send `{twbs, stopping}` to busy connections, and to new ones that have
   yet to send a request, which answer with `Connection: close`;
3. close idle connections, and new ones quiet for a second (a browser's
   preconnect, say);
4. wait up to `drain_timeout` for the rest to finish, then close them;
5. delete the tables and the listener contexts, and forget the session
   secret.

**Code upgrades.** The server waits inside OTP's `gen_server`, and
acceptors and connections loop through fully qualified calls
(`?MODULE:accept_loop/3`, `?MODULE:client_loop/2`), so a reload takes
effect at their next turn. An acceptor killed by a purge is started again
on the new code; a connection busy in old code when it is purged is
closed, and its client reconnects.

## Observability

- **Logs** go through `logger` in domain `[twbs]`, to a console handler of
  twbs's own; the default handler is filtered so nothing shows twice.
  Each request is a report in `[twbs, access]`, which the `access_log`
  file handler also collects, rotated at 10 MB with 5 old files kept. `log_format` picks text
  or JSON lines (`twbs_log`). Request lines reach the console only without
  `access_log`, unless `console_requests` says otherwise: printing them is
  a good part of a small request's cost.
- **Events** (`twbs_events`) follow the telemetry library's shape: request
  start and stop, handler exceptions and timeouts, rate limits, refused
  connections. Handlers run in the emitting process; one that crashes is
  detached and logged.
- **Metrics** (`twbs_metrics`) count those events in lock-free `counters`
  and serve them at `/metrics` in Prometheus' text format.

## Testing

`rebar3 eunit` runs every suite: `twbs_http_tests` (the protocol),
`twbs_features_tests`, `twbs_security_tests`, `twbs_server_tests`
(start, stop, reconfigure), `twbs_session_tests`, `twbs_validate_tests`,
`twbs_sup_tests`, and `twbs_fuzz_tests`, which sends mutated requests and
frames from a fixed seed. `twbs_load` measures throughput and soaks the
server outside EUnit. CI runs it all, Dialyzer and a release on Linux,
Windows and macOS with OTP 27 and 28, and installs, updates and removes
the Windows and Linux services.

## Trade-offs and limits

- **HTTP/1.1 only**, one request at a time per connection; HTTP/2 needs a
  proxy in front.
- **One server per VM:** the gen_server is registered as `twbs` and the
  ETS tables are named.
- **Per-node state:** rate limits, caches and connection counts are not
  shared between nodes behind a load balancer.
- **persistent_term** makes reads free and writes costly, so a server that
  called `reconfigure/1` many times a second would slow the whole VM.
- **Caches start over when full** instead of evicting the oldest entry.
- **Sessions live in the cookie:** nothing to store or share, but about
  4 KB at most, and readable by whoever holds the cookie.
- **Swagger UI comes from a CDN**, so `/docs` needs the browser to reach
  cdn.jsdelivr.net.
