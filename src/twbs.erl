-module(twbs).

-moduledoc """
A small HTTP/1.1 and HTTPS server: static files plus dynamic handler
modules.

```erlang
twbs:start().                    % port 8080, serves priv/www
twbs:start(Port).
twbs:start(Port, DocRoot).
twbs:start(Options).             % see below
twbs:stop().
```

`start/0,1,2` do not link to the caller, so a crash in the shell does not
take the server down. `start_link/0,1,2` take the same arguments but link
to the caller; use them from a supervisor.

## Options (a map, every key optional)

```text
port     => 8080 | false     plain HTTP port; false for HTTPS only
docroot  => "www"            where static files come from
https    => #{port       => 8443,          (default 8443)
              certfile   => "cert.pem",    (required)
              keyfile    => "key.pem",     (required)
              cacertfile => "chain.pem",   (intermediate certificates)
              password   => "..."}         (if the key is encrypted)
redirect => true             plain HTTP answers every request with a
                             redirect to the HTTPS port
routes   => [{"/api/users", users_api}]
                             routes to add at start, so they come back
                             when a supervisor restarts the server
openapi  => #{title => "My API", version => "1.0", description => "..."}
                             info for /openapi.json; false turns off
                             /openapi.json and /docs
validate => true | false     check requests against the handler's
                             openapi/0 before calling it (default true)
max_connections => 1024      open connections allowed at once; past it,
                             new ones get 503 (HTTP) or are closed (HTTPS)
secret   => {env, "TWBS_SECRET"} | <<"at least 32 bytes">>
                             signs session and CSRF cookies; keep it out
                             of version control (default: none)
session  => #{max_age => 604800, ...}
                             signed cookie sessions, see twbs_session.erl
                             (default false; needs secret)
csrf     => false            CSRF tokens for cookie-based pages, see
                             twbs_csrf.erl (needs secret)
middleware => [Module | {Module, Opts}]
                             your own steps in the request pipeline, see
                             twbs_middleware.erl (default [])
acceptors => 10              processes accepting connections on each
                             listen socket, so many arriving at once
                             don't queue behind one
ip       => loopback | any | {192,168,1,10}
                             address to listen on; loopback (the default)
                             means only this computer can connect. loopback
                             and any cover IPv6 too (::1 and ::) where the
                             machine has it
auth     => [{"/api", ["token1", "token2"]}, {"/admin", {env, "ADMIN_TOKENS"}}]
                             paths that need "Authorization: Bearer <token>";
                             {env, Name} reads comma-separated tokens from
                             an environment variable at start, {file, Path}
                             one token per line from a file (# comments);
                             a list may mix tokens and both, as in
                             [{env, "API_TOKENS"}, {file, "data/api_tokens"}]
cors     => #{origins => any | ["https://app.example.com"], max_age => 600}
                             let browser pages from those origins call the
                             server (default false: no CORS headers)
hosts    => #{"api.example.com" => #{routes => [...], auth => [...]},
              "*.example.com" => #{docroot => "sites/www"}}
                             virtual hosts: requests whose Host is one of
                             these (exactly, else the longest *. pattern
                             that fits) use its routes, docroot, auth and
                             cache_control; what it leaves out, and every
                             other host, use the top-level ones (default #{})
file_cache => 1000           ms a static file's lookup is trusted: its
                             checks, size and date, and the contents of
                             files up to 32 KB, so busy files cost no
                             disk access; a change shows within this
                             long (0: look every time)
cache_control => [{"/assets/", 31536000}, {"*.woff2", 604800}]
                             Cache-Control for static files: the first
                             rule whose path prefix or *.extension fits
                             wins; seconds give "public, max-age=N", text
                             is sent as it is. Others get no-cache, so
                             browsers revalidate (default [])
log_format => text | json    how twbs's log lines look, on the console
                             and in access_log (see twbs_log.erl)
access_log => "log/access.log"
                             one line per request, rotated at 10 MB
                             (default false)
console_requests => auto | true | false
                             request lines on the console as well; auto
                             shows them only without access_log
                             (default auto)
limits   => #{max_body => 1048576,        bytes in a request body
              max_upload => 1048576,     a bigger body, up to this, is written
                                         to a temp file for a handler: see
                                         body_file below
              max_client_connections => 64
                                         open at once from one address (IPv6:
                                         one /64); more get 503. Trusted
                                         proxies aren't limited
              max_header_size => 32768,  request line and headers (431/414)
              max_headers => 100,
              idle_timeout => 30000,     ms between requests
              header_timeout => 10000,   ms from request line to last header
              body_timeout => 60000,     ms for the whole body
              drain_timeout => 3000,     ms on stop for requests in progress
              handler_timeout => 30000,  ms for a handler's answer, then 504
              send_timeout => 30000}     ms one write may wait on a client
                                         that doesn't read, then the
                                         connection is closed
                             only the ones given change
security_headers => true     nosniff, X-Frame-Options, frame-ancestors
                             and Referrer-Policy on every response
                             (a handler's own value wins)
csp      => "default-src 'self'; img-src 'self' data:"
                             Content-Security-Policy on every response:
                             what pages may load and run, and from
                             where. frame-ancestors 'none' is added if
                             security_headers is on and the policy has
                             no frame-ancestors. {report_only, Policy}
                             blocks nothing: the browser's console shows
                             what Policy would block. A handler's own
                             policy replaces this one, and /docs has
                             its own (default false: frame-ancestors
                             'none' alone, from security_headers)
coop     => same_origin | same_origin_allow_popups | noopener_allow_popups
                             Cross-Origin-Opener-Policy: cuts the link
                             between your pages and windows of other
                             sites (default false: not sent)
coep     => require_corp | credentialless
                             Cross-Origin-Embedder-Policy: what pages
                             load from other sites must allow it, or is
                             loaded without cookies. With coop =>
                             same_origin it gives them SharedArrayBuffer
                             (default false: not sent)
corp     => same_origin | same_site | cross_origin
                             Cross-Origin-Resource-Policy: which sites
                             may embed what this server sends
                             (default false: not sent)
                             For all three a handler's own value wins
permissions_policy => "camera=(), microphone=(), geolocation=(self)"
                             Permissions-Policy on every response: which
                             browser features pages, and frames in them,
                             may use. () is nobody, (self) only your own
                             pages (a handler's own value wins; default
                             false: not sent)
hsts     => 31536000         Strict-Transport-Security max-age over
                             HTTPS (default false: off, as a self-signed
                             localhost certificate and HSTS don't mix)
trusted_proxies => [{127,0,0,1}, {{10,0,0,0}, 8}]
                             reverse proxies in front (addresses or
                             networks): from them, X-Forwarded-For gives
                             the client and X-Forwarded-Proto the scheme,
                             both read from the right, past the trusted
                             proxies (default []: both headers ignored)
rate_limit => #{requests => 600, per => 60, auth_failures => 10}
                             per client per window of per seconds: more
                             requests get 429 with Retry-After, and after
                             auth_failures 401s so does a good token
                             (default false; /healthz is never limited).
                             An IPv6 client is counted by its /64.
compress => true             gzip handler answers of 1 KB or more in a
                             text type for clients that accept it
health   => true             GET /healthz answers 200 "ok"
metrics  => false            GET /metrics in Prometheus' text format, see
                             twbs_metrics.erl; an auth prefix covering
                             /metrics applies to it
validate_responses => false  log handler answers that don't match their
                             OpenAPI description (twbs_validate.erl)
upload_dir => "~/.cache/twbs/uploads" (the user's own cache folder)
                             where uploads over max_body are written; on
                             Linux and macOS it must be a real folder
                             this user owns, and is set to mode 0700;
                             upload_* files there untouched for an hour
                             are removed at start and every hour
```

```erlang
twbs:start(#{https => #{certfile => "certs/cert.pem", keyfile => "certs/key.pem"}}).
```

Relative file names are taken from the directory erl was started in.
Both ports share the same routes and static files.

## Dynamic content

```erlang
twbs:add_route("/demo", twbs_demo).   % /demo and everything under it
twbs:add_route("/users/:id/posts", posts).   % :id matches one segment
twbs:add_route("api.example.com", "/v1", api_v1).   % for one host only
twbs:remove_route("/demo").
twbs:routes().
```

Of the routes that fit a path, the longest wins, and of two as long the
one with more literal segments ("/users/me" beats "/users/:id").

A handler module exports `handle/1`. It gets a request map:

```text
#{method       => 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE' | ...
                  (HEAD arrives as 'GET' and twbs drops the body;
                   unusual methods arrive as binaries, e.g. <<"PURGE">>)
  scheme       => http | https
  path         => <<"/demo/hello/Ada">> (as sent, still percent-encoded)
  path_info    => [<<"hello">>, <<"Ada">>] (decoded segments after the route)
  query        => [{<<"name">>, <<"Ada">>}]
  query_string => <<"name=Ada">>
  headers      => [{<<"content-type">>, <<"...">>}]  (names in lower case)
  body         => <<"...">>
  peer         => {{127,0,0,1}, 51234}
  client       => {127,0,0,1}     (the peer, or from X-Forwarded-For
                                    behind a trusted proxy)
  version      => {1, 1}
  body_file    => "C:/.../upload_..." (only for a body over max_body;
                                    body is <<>> then)
  bindings     => #{<<"id">> => <<"7">>}  (the route's :name segments)
  request_id   => <<"1f3a9c0e5b7d2468">>  (also sent back as X-Request-Id)
  session      => #{...}                   (with the session option)
  csrf_token   => <<"...">>                (with the csrf option)
  params       => #{<<"id">> => 42}         (only after validation)
  json         => #{<<"name">> => <<"Ada">>} (only after validation of a JSON body)
  form         => #{<<"title">> => ...}     (only after validation of form data,
  parts        => [Part]                     see twbs_validate.erl)}
```

and returns {Status, [{HeaderName, Value}], Body}, where Body is iodata
and Status is 200..599. If `handle/1` crashes or returns anything else,
the client gets a 500. Routes added with `add_route/2` last until the
server stops; the routes option brings its routes back on every start.
twbs_sup runs twbs and users_api under a supervisor.

Streaming: Body may be `{stream, fun produce/1}`. After the head is sent,
`produce(Stream)` runs in the connection process and sends the body with
`twbs:send_chunk(Stream, Data)`; the body ends when it returns (chunked
for HTTP/1.1, then the connection stays open). `twbs:sse(fun produce/1)`
gives a Server-Sent Events answer, whose producer sends events with
`twbs:send_event(Stream, #{data => ..., event => ..., id => ...})`.
When the server stops, a producer waiting in receive gets the message
`{twbs, stopping}`, and one that doesn't can ask `twbs:stopping()`; either
way it should return, or the stream is cut off after drain_timeout.
An SSE stream that has sent nothing for 15 s gets a comment line from
twbs, which keeps proxies from cutting it off and shows when the client
has gone: its producer then gets `{twbs, stopping}` as well.

WebSockets: return `twbs_ws:upgrade(Req, CallbackModule, Arg)`; see
`twbs_ws`.

Uploads: a body over max_body, up to max_upload, isn't read with the
request. Once the request reaches a handler (past the rate limit and
auth, so 100-continue clients send nothing before that), it is written
to a file in upload_dir that the handler gets as body_file, and the
connection closes after the answer. `twbs_multipart:parse(Req)` reads
form data from the body or the file. Move or read the files in
`handle/1`: they are deleted after it answers.

## OpenAPI

```text
GET /openapi.json   OpenAPI 3.1 description of every routed handler
                    that exports openapi/0
GET /docs           Swagger UI for it (loaded from cdn.jsdelivr.net)
```

Both follow auth prefixes like any other path; Swagger UI can't send a
token for /openapi.json, so under auth /docs only works outside a
browser. Integers in JSON bodies, forms and query strings may have at
most 1000 digits; longer ones get 400. An answer lists at most 50
problems, and checking stops about there.

`openapi/0` returns #{paths => #{<<"/">> => ..., <<"/{id}">> => ...},
components => #{schemas => #{...}}}, with paths relative to wherever
the module is routed: twbs adds the route prefix, so moving a handler to
another path moves its spec with it. Text must be binaries (<<"...">>):
the json encoder turns a "string" into a list of numbers. Atoms become
strings, except true, false and null. See `users_api:openapi/0`.

With validate on, twbs checks each request to such a handler against
the operation it matches (parameters, Content-Type, JSON body) and
answers 400, 415 or 422 itself when it doesn't fit; see
`twbs_validate`. Paths and methods the description doesn't list go
to the handler unchecked.

Request bodies may use Content-Length or chunked encoding, up to 1 MB
(max_body); bigger Content-Length bodies up to max_upload go to handlers
as a file, see Uploads above.
Errors twbs answers itself (400, 404, 413, 500, ...) are JSON when the
request's Accept or Content-Type mentions json, and HTML otherwise.
See `users_api` for a REST example.

Time limits: a connection may sit idle for 30 s between requests; once
the request line is in, all headers must follow within 10 s and the
body within 60 s, or the client gets 408.

## Security
Listening on loopback keeps other machines out; ip => any opens the
server to the network. Static paths must match the names on disk
exactly, letter case included, so on Windows and macOS other spellings
and 8.3 short names can't get round auth or the hidden-file rule.
Requests with two Content-Length or Transfer-Encoding headers get 400
(request smuggling), and handlers' headers may not contain line breaks
(response splitting). Paths under an auth prefix need a bearer token,
or get 401 with WWW-Authenticate; /openapi.json marks them so Swagger UI
shows an Authorize button. CORS preflight requests (OPTIONS with an
Origin) are answered by twbs before auth, as browsers send them without
tokens.

## Static files
Files are streamed in 64 KB chunks, never read whole into memory, and
send_timeout covers every chunk. Every file gets an ETag and Last-Modified, with Cache-Control:
no-cache, so browsers revalidate and get a short 304 when nothing
changed. A single "Range: bytes=..." gets 206 (or 416 when it is past
the end). Text files between 1 KB and 1 MB are gzipped for clients
that accept it, once for each version of a file: up to 32 MB of
gzipped files are kept in memory.

## Health, metrics and certificates

```text
GET /healthz       200 "ok" while the server runs (health option)
GET /metrics       request counts, durations, bytes and open
                   connections for Prometheus (metrics option)
twbs:reload_certificates()
                   new HTTPS connections use the certificate files as
                   they are now; the server also looks for changed
                   files every 30 s, so a renewal needs no restart
```

## Logging and monitoring
Messages go through logger (domain [twbs]) to a console handler of
twbs's own; one report per request goes to domain [twbs, access], which
the access_log file handler collects too. log_format picks plain lines
or JSON (`twbs_log`). With access_log set, request lines stay out of the
shell, where printing one is a good part of what a small request costs;
console_requests => true shows them there as well, and false hides them
even without access_log.

`twbs_events` has events for monitoring (request start and stop,
handler crashes and timeouts, rate limits, refused connections), the
way the telemetry library has them; /metrics is built on them.

## The server process
A gen_server registered as twbs. It opens the listen sockets, starts the
acceptors for each (twbs_acceptor), owns the route table, and answers
add_route, remove_route, routes and reconfigure. Requests never pass
through it: each connection has a process of its own (twbs_conn).

The options each listener's connections work with are kept in
persistent_term, read for every request, so `reconfigure/1` changes
them for open connections too, without closing a socket.

Being a gen_server it waits inside OTP's gen_server module, so reloading
twbs never kills it, and `sys:get_state(twbs)`, `sys:trace(twbs, true)`,
`sys:suspend/1` and release upgrades work. An acceptor that a reload kills
is started again on the new code. Connections busy in old code when it
is purged are closed; clients just reconnect. `stop/0`, `proc_lib:stop/1`
and a supervisor's shutdown all go through `terminate/2`, which closes
every open connection.
""".

-behaviour(gen_server).

-export([start/0, start/1, start/2,
         start_link/0, start_link/1, start_link/2,
         stop/0,
         add_route/2, add_route/3, remove_route/1, remove_route/2, routes/0, routes/1,
         reconfigure/1,
         reload_certificates/0,
         send_chunk/2, sse/1, sse/2, send_event/2, stopping/0]).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3, format_status/1]).

-export_type([options/0, request/0, response/0, stream/0, event/0]).

-type options() :: #{
	port => inet:port_number() | false,
	docroot => file:filename_all(),
	https => https_options() | undefined,
	redirect => boolean(),
	routes => [{iodata(), module()}],
	openapi => #{title => iodata(), version => iodata(), description => iodata()} | false,
	validate => boolean(),
	max_connections => pos_integer(),
	acceptors => pos_integer(),
	middleware => [module() | {module(), term()}],
	secret => iodata() | {env, string()},
	session => twbs_session:options() | false,
	csrf => boolean(),
	log_format => text | json,
	cache_control => [{iodata(), non_neg_integer() | iodata()}],
	hosts => #{iodata() => host_options()},
	file_cache => non_neg_integer(),
	ip => loopback | any | inet:ip_address(),
	auth => [{iodata(), token_source()}],
	cors => #{origins => any | [iodata()], max_age => non_neg_integer()} | false,
	access_log => file:filename_all() | false,
	console_requests => auto | boolean(),
	limits => #{atom() => pos_integer()},
	security_headers => boolean(),
	csp => iodata() | {report_only, iodata()} | false,
	coop => same_origin | same_origin_allow_popups | noopener_allow_popups | false,
	coep => require_corp | credentialless | false,
	corp => same_origin | same_site | cross_origin | false,
	permissions_policy => iodata() | false,
	hsts => non_neg_integer() | false,
	trusted_proxies => [inet:ip_address() | {inet:ip_address(), non_neg_integer()}],
	rate_limit => #{requests => pos_integer(), per => pos_integer(), auth_failures => pos_integer()} | false,
	compress => boolean(),
	health => boolean(),
	metrics => boolean(),
	validate_responses => boolean(),
	upload_dir => file:filename_all()}.

%% See tokens/1.
-type token_source() :: token_place() | [iodata() | token_place()].
-type token_place() :: {env, string()} | {file, file:filename_all()}.

-type host_options() :: #{
	routes => [{iodata(), module()}],
	docroot => file:filename_all(),
	auth => list(),
	cache_control => list()}.

-type https_options() :: #{
	port => inet:port_number(),
	certfile := file:filename_all(),
	keyfile := file:filename_all(),
	cacertfile => file:filename_all(),
	password => string()}.

-doc "What a handler's `handle/1` gets; see the comment at the top.".
-type request() :: #{
	method := atom() | binary(),
	scheme := http | https,
	path := binary() | undefined,
	path_info => [binary()],
	query := [{binary(), binary() | true}],
	query_string := binary(),
	headers := [{binary(), binary()}],
	body := binary(),
	peer := {inet:ip_address(), inet:port_number()} | undefined,
	client := inet:ip_address() | undefined,
	version => {non_neg_integer(), non_neg_integer()},
	body_file => file:filename_all(),
	form => map(),
	parts => [twbs_multipart:part()],
	bindings => #{binary() => binary()},
	request_id => binary(),
	session => map(),
	csrf_token => binary(),
	upload => {conn(), non_neg_integer()},
	params => #{binary() => term()},
	json => term()}.

-doc """
What a handler returns. Status must be 200..599. With {stream, Producer}
as the body, Producer(Stream) is called once the head has been sent and
writes the body with `send_chunk/2` or `send_event/2`; the body ends when it
returns. A 101 with a websocket body comes from `twbs_ws:upgrade/3,4`.
""".
-type response() :: {100..599, [{iodata(), iodata()}], body()}.
-type body() :: iodata() | {stream, fun((stream()) -> term())} | {websocket, module(), term(), twbs_ws:options()}.

-type conn() :: {gen_tcp, inet:socket()} | {ssl, ssl:sslsocket()}.
-opaque stream() :: {twbs_stream, conn(), chunked | close} | {twbs_sse, pid()}.

-doc "A Server-Sent Event; a bare iodata() is the same as #{data => Data}.".
-type event() :: iodata() | #{
	data => iodata(),
	event => iodata(),
	id => iodata(),
	retry => non_neg_integer(),
	comment => iodata()}.

%% listeners: [{Scheme, Port, ListenSocket, Acceptors, ContextKey}]
-record(state, {
	listeners = [] :: list(),
	drain_timeout = 0 :: non_neg_integer(),
	certs = [] :: [file:filename_all()],
	%% The options as given to start, and as checked.
	given = #{} :: map() | hidden,
	opts = #{} :: map() | hidden}).
-define(NOT_RELOADABLE, [port, ip, https, redirect, acceptors]).

%% How long, from the time it came, stopping waits for a new connection's
%% first request: a moment after connecting is when it is sent, while one
%% that has sent nothing for longer is a browser's preconnect, say.
-define(NEW_PATIENCE, 1000).

-include("../include/twbs.hrl").

%% For twbs's other modules; not part of the API.
-export([address_bits/1, mark/1, token_hash/1]).

%% ---------------------------------------------------------------------
%% API
%% ---------------------------------------------------------------------

-doc """
Starts the server with the default options: plain HTTP on port 8080,
for this computer only, serving priv/www.
""".
-spec start() -> {ok, pid()} | {error, term()}.
start() -> start(#{}).

-doc """
Starts the server on Port, or with Options (see the module
documentation). Neither links to the caller. {error, Reason} for an
option that isn't valid or a port that can't be opened, and
`{error, {already_running, twbs}}` while a server runs.
""".
-spec start(inet:port_number() | options()) -> {ok, pid()} | {error, term()}.
start(Port) when is_integer(Port) -> start(#{port => Port});
start(Opts) when is_map(Opts) -> start_server(start, Opts).

-doc "Starts the server on Port, serving static files from DocRoot.".
-spec start(inet:port_number(), file:filename_all()) -> {ok, pid()} | {error, term()}.
start(Port, DocRoot) -> start(#{port => Port, docroot => DocRoot}).

-doc "As `start/0`, but linked to the caller, for a supervisor.".
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() -> start_link(#{}).

-doc "As `start/1`, but linked to the caller, for a supervisor.".
-spec start_link(inet:port_number() | options()) -> {ok, pid()} | {error, term()}.
start_link(Port) when is_integer(Port) -> start_link(#{port => Port});
start_link(Opts) when is_map(Opts) -> start_server(start_link, Opts).

-doc "As `start/2`, but linked to the caller, for a supervisor.".
-spec start_link(inet:port_number(), file:filename_all()) -> {ok, pid()} | {error, term()}.
start_link(Port, DocRoot) -> start_link(#{port => Port, docroot => DocRoot}).

start_server(How, Opts)
->
	case options(Opts) of
		{ok, Full}
		->
			case gen_server:How({local, ?MODULE}, ?MODULE, {Opts, Full}, []) of
				{error, {already_started, _Pid}} -> {error, {already_running, ?MODULE}};
				Result -> Result
			end;
		Error -> Error
	end
.

-doc """
Returns once the server has closed its ports and connections and is
gone, so a new one can start straight away.
""".
-spec stop() -> ok | {error, not_running}.
stop()
->
	try
		gen_server:stop(?MODULE)
	catch
		exit:noproc -> {error, not_running}
	end
.

-doc """
Send every request whose path starts with Prefix to Module:handle/1.
The longest matching prefix wins, and routes win over static files.
With Host, only for that host of the hosts option.
""".
-spec add_route(iodata(), module()) -> ok | {error, term()}.
add_route(Prefix, Module) -> add_route(default, Prefix, Module).

-doc """
As `add_route/2`, for requests to Host only, one of the hosts option's
names; default stands for the top-level routes. Module must export
handle/1, or it is `{error, {no_handle_function, Module}}`.
""".
-spec add_route(default | iodata(), iodata(), module()) -> ok | {error, term()}.
add_route(Host, Prefix, Module)
->
	case check_handler(Module) of
		ok -> call({add_route, host_key(Host), twbs_router:route_key(Prefix), Module});
		Error -> Error
	end
.

host_key(default) -> default;
host_key(Host) -> twbs_text:lower(unicode:characters_to_binary(Host)).

check_handler(Module)
->
	case code:ensure_loaded(Module) of
		{module, Module}
		->
			case erlang:function_exported(Module, handle, 1) of
				true -> ok;
				false -> {error, {no_handle_function, Module}}
			end;
		{error, Reason} -> {error, {cannot_load, Module, Reason}}
	end
.

-doc "Removes the route for Prefix; `{error, no_such_route}` when there is none.".
-spec remove_route(iodata()) -> ok | {error, no_such_route | not_running | term()}.
remove_route(Prefix) -> remove_route(default, Prefix).

-doc "As `remove_route/1`, for a route of Host (see `add_route/3`).".
-spec remove_route(default | iodata(), iodata()) -> ok | {error, no_such_route | not_running | term()}.
remove_route(Host, Prefix) -> call({remove_route, host_key(Host), twbs_router:route_key(Prefix)}).

-doc """
The routes, as `[{Prefix, Module}]` sorted by prefix, or
`{error, not_running}`.
""".
-spec routes() -> [{binary(), module()}] | {error, not_running | term()}.
routes() -> routes(default).

-doc "As `routes/0`, for the routes of Host (see `add_route/3`).".
-spec routes(default | iodata()) -> [{binary(), module()}] | {error, not_running | term()}.
routes(Host) -> call({routes, host_key(Host)}).

-doc """
Changes options while the server runs: Changes is merged into the
options it was started with, checked as `start/1` checks them, and
applied without closing a socket. Open connections take the new
options from their next request. Giving routes or hosts replaces the
route table, routes added with `add_route/2,3` included. The listen
sockets can't change: port, ip, https, redirect and acceptors give
{error, {not_reloadable, Key}} (certificates have `reload_certificates/0`).
""".
-spec reconfigure(options()) -> ok | {error, term()}.
reconfigure(Changes) when is_map(Changes) -> call({reconfigure, Changes}).

-doc """
Makes new HTTPS connections use the certificate and key files as they
are now, e.g. after a renewal; connections already open keep the old
ones. The server also does this by itself within 30 seconds of the
files changing.
""".
-spec reload_certificates() -> ok | {error, not_running | no_https | {bad_certificate_file, file:filename_all()}}.
reload_certificates() -> call(reload_certificates).

-doc """
Sends part of a streamed body. {error, _} once the client has gone, so
the producer should stop then.
""".
-spec send_chunk(stream(), iodata()) -> ok | {error, term()}.
send_chunk(Stream, Data)
->
	case iolist_size(Data) of
		%% An empty chunk would end the body.
		0 -> ok;
		Size
		->
			twbs_http:count_stream_bytes(Size),
			case Stream of
				{twbs_stream, Conn, Framing} -> twbs_http:write_chunk(Conn, Framing, Data);
				{twbs_sse, Writer} -> twbs_http:sse_send(Writer, Data)
			end
	end
.

-doc """
A Server-Sent Events response; Producer sends the events with
`send_event/2`. When nothing has been sent for 15 s, twbs sends a comment
line itself: proxies cut connections that stay quiet, and a client that
has gone is only noticed when a write fails. Once it has, the producer
gets the message {twbs, stopping}, as when the server stops, and should
return. `sse/2` takes #{heartbeat => Ms}, or false for no comment lines.
""".
-spec sse(fun((stream()) -> term())) -> response().
sse(Producer) -> sse(Producer, #{}).

-doc """
As `sse/1`, with options: `#{heartbeat => Ms}` sets how long a stream
may stay quiet before twbs sends a comment line (15 s by default), and
`#{heartbeat => false}` sends none.
""".
-spec sse(fun((stream()) -> term()), #{heartbeat => pos_integer() | false}) -> response().
sse(Producer, Opts) when is_function(Producer, 1), is_map(Opts)
->
	Heartbeat = heartbeat(maps:get(heartbeat, Opts, ?SSE_HEARTBEAT)),
	Headers = [
		{"Content-Type", "text/event-stream"},
		{"Cache-Control", "no-store"},
		{"X-Accel-Buffering", "no"}],
	{200, Headers, {stream, fun (Stream) -> twbs_http:sse_stream(Stream, Producer, Heartbeat) end}}
.

heartbeat(false) -> false;
heartbeat(Ms) when is_integer(Ms), Ms > 0 -> Ms;
heartbeat(_Other) -> error({bad_option, heartbeat}).

-doc """
For a stream producer or a WebSocket callback, in the connection
process: true once the server is stopping, or once the client of a
Server-Sent Events stream has gone. A producer that waits in receive
gets the message {twbs, stopping} instead, and should match it and
return; otherwise the stream is cut off after drain_timeout.
""".
-spec stopping() -> boolean().
stopping() -> twbs_conn:draining().

-doc """
Sends one Server-Sent Event: a map of data, event, id and retry, or the
data alone. {error, _} once the client has gone.
""".
-spec send_event(stream(), event()) -> ok | {error, term()}.
send_event(Stream, Event) when is_map(Event) -> send_chunk(Stream, [twbs_http:event_lines(Event), "\n"]);
send_event(Stream, Data) -> send_event(Stream, #{data => Data}).

call(Cmd)
->
	try
		gen_server:call(?MODULE, Cmd, ?CALL_TIMEOUT)
	catch
		exit:{noproc, _} -> {error, not_running};
		exit:{timeout, _} -> {error, timeout}
	end
.

%% ---------------------------------------------------------------------
%% Options: fill in defaults and check them before starting, so a typo
%% or a missing certificate comes back as a clear error.
%% ---------------------------------------------------------------------

options(Opts)
->
	Defaults = #{
		port => ?DEFAULT_PORT,
		docroot => default_docroot(),
		https => undefined,
		redirect => false,
		routes => [],
		openapi => ?OPENAPI_INFO,
		validate => true,
		max_connections => ?DEFAULT_MAX_CONNECTIONS,
		acceptors => ?DEFAULT_ACCEPTORS,
		middleware => [],
		secret => undefined,
		session => false,
		csrf => false,
		log_format => text,
		cache_control => [],
		hosts => #{},
		file_cache => 1000,
		ip => loopback,
		auth => [],
		cors => false,
		access_log => false,
		console_requests => auto,
		limits => #{},
		security_headers => true,
		csp => false,
		coop => false,
		coep => false,
		corp => false,
		permissions_policy => false,
		hsts => false,
		trusted_proxies => [],
		rate_limit => false,
		compress => true,
		health => true,
		metrics => false,
		validate_responses => false,
		upload_dir => twbs_router:default_upload_dir()},
	case maps:keys(maps:without(maps:keys(Defaults), Opts)) of
		[Key | _] -> {error, {unknown_option, Key}};
		[] -> check_options(maps:merge(Defaults, Opts), ?OPTION_ORDER)
	end
.

%% https comes first: the port and redirect checks look at it.
check_options(Opts, []) -> {ok, Opts};
check_options(Opts, [Key | Keys])
->
	case check_option(Key, maps:get(Key, Opts), Opts) of
		{ok, Value} -> check_options(Opts#{Key := Value}, Keys);
		{error, Reason} -> {error, Reason}
	end
.

%% {ok, Value} with the value in the form the server works with, or
%% {error, Reason}.
check_option(https, Https, _Opts) -> https_options(Https);
check_option(docroot, DocRoot, _Opts) -> {ok, filename:absname(DocRoot)};
check_option(upload_dir, Dir, _Opts) when is_binary(Dir) -> {ok, filename:absname(Dir)};
check_option(upload_dir, Dir, _Opts) when is_list(Dir), Dir =/= []
->
	case io_lib:char_list(Dir) of
		true -> {ok, filename:absname(Dir)};
		false -> {error, {bad_option, upload_dir}}
	end
;
check_option(port, false, #{https := undefined}) -> {error, no_listeners};
check_option(port, false, _Opts) -> {ok, false};
check_option(port, Port, _Opts) when is_integer(Port), Port >= 0, Port =< 65535 -> {ok, Port};
check_option(redirect, true, #{https := undefined}) -> {error, redirect_needs_https};
check_option(redirect, Redirect, _Opts) when is_boolean(Redirect) -> {ok, Redirect};
check_option(routes, Routes, _Opts) -> check_routes(Routes);
check_option(openapi, OpenApi, _Opts) -> openapi_options(OpenApi);
check_option(validate, Validate, _Opts) when is_boolean(Validate) -> {ok, Validate};
check_option(max_connections, Max, _Opts) when is_integer(Max), Max >= 1 -> {ok, Max};
check_option(acceptors, Count, _Opts) when is_integer(Count), Count >= 1, Count =< 1000 -> {ok, Count};
check_option(middleware, List, _Opts) when is_list(List) -> middleware_options(List, []);
check_option(secret, Secret, _Opts) -> secret_option(Secret);
check_option(session, false, _Opts) -> {ok, false};
check_option(session, _Session, #{secret := undefined}) -> {error, {missing_option, secret}};
check_option(session, Session, _Opts) when is_map(Session) -> session_options(Session);
check_option(csrf, true, #{secret := undefined}) -> {error, {missing_option, secret}};
check_option(csrf, Csrf, _Opts) when is_boolean(Csrf) -> {ok, Csrf};
check_option(log_format, Format, _Opts) when Format =:= text; Format =:= json -> {ok, Format};
check_option(cache_control, Rules, _Opts) when is_list(Rules) -> cache_rules(Rules, []);
check_option(hosts, Hosts, Opts) when is_map(Hosts) -> host_options(maps:to_list(Hosts), Opts, #{});
check_option(file_cache, Ms, _Opts) when is_integer(Ms), Ms >= 0 -> {ok, Ms};
check_option(ip, Ip, _Opts) when Ip =:= loopback; Ip =:= any -> {ok, Ip};
check_option(ip, Ip, _Opts) when is_tuple(Ip)
->
	case inet:is_ip_address(Ip) of
		true -> {ok, Ip};
		false -> {error, {bad_option, ip}}
	end
;
check_option(auth, Auth, _Opts) -> auth_options(Auth);
check_option(cors, Cors, _Opts) -> cors_options(Cors);
check_option(access_log, false, _Opts) -> {ok, false};
check_option(access_log, File, _Opts) when is_list(File); is_binary(File) -> {ok, filename:absname(File)};
check_option(console_requests, On, _Opts) when On =:= auto; is_boolean(On) -> {ok, On};
check_option(limits, Limits, _Opts) when is_map(Limits) -> limits_options(Limits);
check_option(security_headers, On, _Opts) when is_boolean(On) -> {ok, On};
check_option(csp, Csp, #{security_headers := On}) -> csp_options(Csp, On);
check_option(coop, Value, _Opts)
->
	isolation_option(coop, Value, [same_origin, same_origin_allow_popups, noopener_allow_popups])
;
check_option(coep, Value, _Opts) -> isolation_option(coep, Value, [require_corp, credentialless]);
check_option(corp, Value, _Opts) -> isolation_option(corp, Value, [same_origin, same_site, cross_origin]);
check_option(permissions_policy, Policy, _Opts) -> permissions_options(Policy);
check_option(hsts, false, _Opts) -> {ok, false};
check_option(hsts, MaxAge, _Opts) when is_integer(MaxAge), MaxAge >= 0 -> {ok, MaxAge};
check_option(trusted_proxies, Proxies, _Opts) when is_list(Proxies) -> proxy_options(Proxies, []);
check_option(rate_limit, false, _Opts) -> {ok, false};
check_option(rate_limit, Limit, _Opts) when is_map(Limit) -> rate_options(Limit);
check_option(Key, Value, _Opts) when Key =:= compress; Key =:= health; Key =:= metrics; Key =:= validate_responses
->
	case is_boolean(Value) of
		true -> {ok, Value};
		false -> {error, {bad_option, Key}}
	end
;
check_option(Key, _Value, _Opts) -> {error, {bad_option, Key}}.

%% #{Name => Settings}, with names in lower case and each setting checked
%% as the top-level option of the same name.
host_options([], _Opts, Acc) -> {ok, Acc};
host_options([{Name, Settings} | Rest], Opts, Acc) when is_map(Settings), is_list(Name) orelse is_binary(Name)
->
	Key = twbs_text:lower(unicode:characters_to_binary(Name)),
	case maps:keys(maps:without([routes, docroot, auth, cache_control], Settings)) of
		[Unknown | _] -> {error, {unknown_host_option, Name, Unknown}};
		[]
		->
			case check_host_settings(maps:to_list(Settings), Opts, #{}) of
				{ok, Checked} -> host_options(Rest, Opts, Acc#{Key => Checked});
				{error, Reason} -> {error, {bad_host, Name, Reason}}
			end
	end
;
host_options(_Hosts, _Opts, _Acc) -> {error, {bad_option, hosts}}.

check_host_settings([], _Opts, Acc) -> {ok, Acc};
check_host_settings([{Key, Value} | Rest], Opts, Acc)
->
	case check_option(Key, Value, Opts) of
		{ok, Checked} -> check_host_settings(Rest, Opts, Acc#{Key => Checked});
		{error, Reason} -> {error, Reason}
	end
.

%% [{Pattern, Value}] -> [{{prefix, Path} | {suffix, ".ext"}, HeaderValue}]
cache_rules([], Acc) -> {ok, lists:reverse(Acc)};
cache_rules([{Pattern, Value} | Rest], Acc)
	when is_list(Pattern) orelse is_binary(Pattern), is_integer(Value) orelse is_list(Value) orelse is_binary(Value)
->
	Header = case Value of
		Seconds when is_integer(Seconds), Seconds >= 0 -> <<"public, max-age=", (integer_to_binary(Seconds))/binary>>;
		Seconds when is_integer(Seconds) -> error;
		Text -> iolist_to_binary(Text)
	end,
	case {cache_pattern(unicode:characters_to_binary(Pattern)), Header} of
		{error, _} -> {error, {bad_option, cache_control}};
		{_, error} -> {error, {bad_option, cache_control}};
		{Match, _} -> cache_rules(Rest, [{Match, Header} | Acc])
	end
;
cache_rules(_Rules, _Acc) -> {error, {bad_option, cache_control}}.

cache_pattern(<<"*.", Ext/binary>>) when Ext =/= <<>> -> {suffix, twbs_text:lower(<<".", Ext/binary>>)};
cache_pattern(Path = <<"/", _/binary>>) -> {prefix, Path};
cache_pattern(_Pattern) -> error.

%% The secret as bytes, read from the environment for {env, Name}. The
%% errors never show it.
secret_option(undefined) -> {ok, undefined};
secret_option({env, Name}) when is_list(Name)
->
	case os:getenv(Name) of
		false -> {error, {missing_secret, Name}};
		Value -> secret_option(unicode:characters_to_binary(Value))
	end
;
secret_option(Secret) when is_binary(Secret), byte_size(Secret) >= 32 -> {ok, Secret};
secret_option(Secret) when is_binary(Secret) -> {error, {bad_option, secret, shorter_than_32_bytes}};
secret_option(Secret) when is_list(Secret)
->
	case unicode:characters_to_binary(Secret) of
		Bytes when is_binary(Bytes) -> secret_option(Bytes);
		_ -> {error, {bad_option, secret}}
	end
;
secret_option(_Secret) -> {error, {bad_option, secret}}.

session_options(Session)
->
	Known = [cookie, max_age, secure, same_site, path],
	Checks = [
		{max_age, fun is_positive/1},
		{secure, fun is_secure/1},
		{same_site, fun is_same_site/1},
		{cookie, fun is_cookie_name/1},
		{path, fun is_text/1}],
	case maps:keys(maps:without(Known, Session)) of
		[Key | _] -> {error, {unknown_session_option, Key}};
		[]
		->
			case [Key || {Key, Check} <- Checks, {ok, Value} <- [maps:find(Key, Session)], not Check(Value)] of
				[Key | _] -> {error, {bad_session_option, Key}};
				[] -> {ok, Session}
			end
	end
.

is_positive(Value) -> is_integer(Value) andalso Value > 0.

is_cookie_name(auto) -> true;
is_cookie_name(Name) -> is_text(Name).

is_secure(Value) -> Value =:= auto orelse is_boolean(Value).

is_same_site(Value) -> lists:member(Value, [lax, strict, none]).

%% [Module | {Module, Opts}] -> [{Module, Opts}], each module loaded and
%% exporting request/2 or response/3.
middleware_options([], Acc) -> {ok, lists:reverse(Acc)};
middleware_options([Module | Rest], Acc) when is_atom(Module) -> middleware_options([{Module, []} | Rest], Acc);
middleware_options([{Module, Opts} | Rest], Acc) when is_atom(Module)
->
	Loaded = code:ensure_loaded(Module) =:= {module, Module},
	Hooks = Loaded andalso (exports(Module, request, 2) orelse exports(Module, response, 3)),
	case Hooks of
		true -> middleware_options(Rest, [{Module, Opts} | Acc]);
		false -> {error, {bad_middleware, Module}}
	end
;
middleware_options(_List, _Acc) -> {error, {bad_option, middleware}}.

exports(Module, Function, Arity) -> erlang:function_exported(Module, Function, Arity).

%% [Address | {Address, PrefixLength}] -> [{Address, PrefixLength}]: one
%% address, or a network such as {{10, 0, 0, 0}, 8}.
proxy_options([], Acc) -> {ok, lists:reverse(Acc)};
proxy_options([{Address, Prefix} | Rest], Acc) when is_integer(Prefix), Prefix >= 0
->
	case inet:is_ip_address(Address) andalso Prefix =< address_bits(Address) of
		true -> proxy_options(Rest, [{Address, Prefix} | Acc]);
		false -> {error, {bad_option, trusted_proxies}}
	end
;
proxy_options([Address | Rest], Acc)
->
	case inet:is_ip_address(Address) of
		true -> proxy_options(Rest, [{Address, address_bits(Address)} | Acc]);
		false -> {error, {bad_option, trusted_proxies}}
	end
.

-doc false.
address_bits(Address) when tuple_size(Address) =:= 4 -> 32;
address_bits(_Address) -> 128.

%% requests per client per window of per seconds, and failed logins
%% (401s) per client per window before even good tokens get 429.
rate_options(Limit)
->
	Full = maps:merge(#{requests => 600, per => 60, auth_failures => 10}, Limit),
	case maps:keys(maps:without([requests, per, auth_failures], Full)) of
		[Key | _] -> {error, {unknown_rate_limit, Key}};
		[]
		->
			case [Key || {Key, Value} <- maps:to_list(Full), not (is_integer(Value) andalso Value > 0)] of
				[Key | _] -> {error, {bad_rate_limit, Key}};
				[] -> {ok, Full}
			end
	end
.

%% Only the limits given change; each must be a positive integer.
limits_options(Limits)
->
	case maps:keys(maps:without(maps:keys(?LIMITS), Limits)) of
		[Key | _] -> {error, {unknown_limit, Key}};
		[]
		->
			case [Key || {Key, Value} <- maps:to_list(Limits), not (is_integer(Value) andalso Value > 0)] of
				[Key | _] -> {error, {bad_limit, Key}};
				[] -> {ok, maps:merge(?LIMITS, Limits)}
			end
	end
.

%% [{Prefix, Tokens}] -> [{RouteKey, [TokenHash]}]. Only SHA-256 hashes of
%% the tokens are kept, which also makes comparing them take the same time
%% whether a guess is close or not.
auth_options(Auth) when is_list(Auth) -> auth_entries(Auth, []);
auth_options(_Auth) -> {error, {bad_option, auth}}.

auth_entries([], Acc) -> {ok, lists:reverse(Acc)};
auth_entries([{Prefix, Source} | Rest], Acc) when is_list(Prefix); is_binary(Prefix)
->
	case tokens(Source) of
		{ok, Tokens}
		->
			Entry = {twbs_router:route_key(Prefix), [token_hash(Token) || Token <- Tokens]},
			auth_entries(Rest, [Entry | Acc]);
		error -> {error, {bad_auth_tokens, Prefix}};
		Error = {error, _Reason} -> Error
	end
;
auth_entries(_Auth, _Acc) -> {error, {bad_option, auth}}.

%% Where the tokens come from: {env, Name} for a comma-separated list in an
%% environment variable, {file, Path} for one token per line in a file, or
%% a list of tokens and such sources together. An unset variable or a
%% missing file gives no tokens; a file that can't be read stops the start.
tokens({env, Name}) when is_list(Name)
->
	case os:getenv(Name) of
		false -> {ok, []};
		Value -> {ok, [Token || Token <- [string:trim(Part) || Part <- string:lexemes(Value, ",")], Token =/= ""]}
	end
;
tokens({file, Path}) when is_list(Path); is_binary(Path)
->
	case file:read_file(Path) of
		{ok, Bytes} -> {ok, file_tokens(Bytes)};
		{error, enoent} -> {ok, []};
		{error, Reason} -> {error, {auth_tokens_file, Path, Reason}}
	end
;
tokens(Sources) when is_list(Sources) -> collect_tokens(Sources, []);
tokens(_Source) -> error.

collect_tokens([], Acc) -> {ok, lists:append(lists:reverse(Acc))};
collect_tokens([Source | Rest], Acc) when is_tuple(Source)
->
	case tokens(Source) of
		{ok, Tokens} -> collect_tokens(Rest, [Tokens | Acc]);
		Error -> Error
	end
;
collect_tokens([Token | Rest], Acc)
->
	case is_text(Token) of
		true -> collect_tokens(Rest, [[Token] | Acc]);
		false -> error
	end
.

%% One token per line, spaces around it ignored; blank lines and lines
%% starting with # are skipped. Windows editors may save UTF-8 with a BOM,
%% and Windows PowerShell's > writes UTF-16: both are read as text.
file_tokens(<<16#EF, 16#BB, 16#BF, Bytes/binary>>) -> file_tokens(Bytes);
file_tokens(<<16#FF, 16#FE, Bytes/binary>>) -> file_tokens(unicode:characters_to_binary(Bytes, {utf16, little}));
file_tokens(Bytes) when is_binary(Bytes)
->
	Lines = [string:trim(Line) || Line <- binary:split(Bytes, <<"\n">>, [global])],
	[Line || Line <- Lines, Line =/= <<>>, binary:first(Line) =/= $#]
;
file_tokens(_Bytes) -> [].

%% A token from a client is hashed as the bytes it sent, which need not be
%% UTF-8; one from the options as its UTF-8 bytes.
-doc false.
token_hash(Token) when is_binary(Token) -> crypto:hash(sha256, Token);
token_hash(Token) -> crypto:hash(sha256, unicode:characters_to_binary(Token)).

is_text(Text) when is_binary(Text) -> Text =/= <<>>;
is_text(Text) -> Text =/= [] andalso io_lib:printable_unicode_list(Text).

cors_options(false) -> {ok, false};
cors_options(Cors) when is_map(Cors)
->
	case maps:keys(maps:without([origins, max_age], Cors)) of
		[Key | _] -> {error, {unknown_cors_option, Key}};
		[] -> cors_values(maps:merge(#{origins => any, max_age => 600}, Cors))
	end
;
cors_options(_Cors) -> {error, {bad_option, cors}}.

%% Origins are compared in lower case, as binaries.
cors_values(Cors = #{origins := Origins, max_age := MaxAge}) when is_integer(MaxAge), MaxAge >= 0
->
	case Origins of
		any -> {ok, Cors};
		_ when is_list(Origins)
		->
			case lists:all(fun is_text/1, Origins) of
				true -> {ok, Cors#{origins := [origin_key(Origin) || Origin <- Origins]}};
				false -> {error, {bad_option, cors}}
			end;
		_ -> {error, {bad_option, cors}}
	end
;
cors_values(_Cors) -> {error, {bad_option, cors}}.

origin_key(Origin) -> twbs_text:lower(unicode:characters_to_binary(Origin)).

%% The policy as a binary, ready to send. One that is only reported goes
%% out next to the usual frame-ancestors, so it needs none added.
csp_options(false, _On) -> {ok, false};
csp_options({report_only, Policy}, _On)
->
	case header_text(Policy) of
		error -> {error, {bad_option, csp}};
		Text -> {ok, {report_only, Text}}
	end
;
csp_options(Policy, On)
->
	case header_text(Policy) of
		error -> {error, {bad_option, csp}};
		Text -> {ok, csp_framing(Text, On)}
	end
.

%% An option's text for a header, or error. Printable ASCII only: a line
%% break would end the header.
header_text(Value) when is_list(Value); is_binary(Value)
->
	try twbs_text:trim(Value) of
		<<>> -> error;
		Text
		->
			case lists:all(fun printable/1, binary_to_list(Text)) of
				true -> Text;
				false -> error
			end
	catch
		error:badarg -> error
	end
;
header_text(_Value) -> error.

printable(Char) -> Char >= 32 andalso Char =< 126.

csp_framing(Policy, false) -> Policy;
csp_framing(Policy, true)
->
	Directives = binary:split(twbs_text:lower(Policy), [<<";">>, <<",">>], [global]),
	case lists:any(fun is_framing/1, Directives) of
		true -> Policy;
		false -> <<Policy/binary, "; ", ?NO_FRAMING>>
	end
.

is_framing(Directive) -> hd(binary:split(twbs_text:trim(Directive), <<" ">>)) =:= <<"frame-ancestors">>.

%% Browsers ignore the whole header when one part of it is malformed, such
%% as camera 'none' from the older Feature-Policy, so each part is checked.
permissions_options(false) -> {ok, false};
permissions_options(Policy)
->
	Text = header_text(Policy),
	case Text =/= error andalso lists:all(fun is_permission/1, binary:split(Text, <<",">>, [global])) of
		true -> {ok, Text};
		false -> {error, {bad_option, permissions_policy}}
	end
.

is_permission(Part) -> re:run(twbs_text:trim(Part), ?PERMISSION, [{capture, none}]) =:= match.

%% The header's value for one of the Allowed atoms: same_origin is sent as
%% same-origin.
isolation_option(_Key, false, _Allowed) -> {ok, false};
isolation_option(Key, Value, Allowed)
->
	case lists:member(Value, Allowed) of
		true -> {ok, binary:replace(atom_to_binary(Value), <<"_">>, <<"-">>, [global])};
		false -> {error, {bad_option, Key}}
	end
.

%% The info block of /openapi.json, with the text turned into binaries so
%% the json encoder writes strings.
openapi_options(false) -> {ok, false};
openapi_options(Info) when is_map(Info)
->
	case maps:keys(maps:without([title, version, description], Info)) of
		[Key | _] -> {error, {unknown_openapi_option, Key}};
		[]
		->
			Full = maps:merge(?OPENAPI_INFO, Info),
			{ok, maps:from_list([{Key, unicode:characters_to_binary(Text)} || {Key, Text} <- maps:to_list(Full)])}
	end
;
openapi_options(_OpenApi) -> {error, {bad_option, openapi}}.

%% [{Prefix, Module}] -> {ok, [{RouteKey, Module}]}, checking every handler.
check_routes([]) -> {ok, []};
check_routes([{Prefix, Module} | Rest]) when is_list(Prefix); is_binary(Prefix)
->
	case check_handler(Module) of
		ok
		->
			case check_routes(Rest) of
				{ok, Keys} -> {ok, [{twbs_router:route_key(Prefix), Module} | Keys]};
				RestError -> RestError
			end;
		HandlerError -> HandlerError
	end
;
check_routes(_Routes) -> {error, {bad_option, routes}}.

https_options(undefined) -> {ok, undefined};
https_options(Https) when is_map(Https)
->
	case maps:keys(maps:without([port, certfile, keyfile, cacertfile, password], Https)) of
		[Key | _] -> {error, {unknown_https_option, Key}};
		[]
		->
			Tls = maps:merge(#{port => ?DEFAULT_TLS_PORT}, Https),
			case [Key || Key <- [certfile, keyfile], not maps:is_key(Key, Tls)] of
				[Missing | _] -> {error, {missing_https_option, Missing}};
				[] -> check_files(Tls)
			end
	end
;
https_options(_Https) -> {error, {bad_option, https}}.

check_files(Tls)
->
	Files = [{Key, File} || Key <- [certfile, keyfile, cacertfile], {ok, File} <- [maps:find(Key, Tls)]],
	case [{Key, File} || {Key, File} <- Files, not filelib:is_regular(File)] of
		[{Key, File} | _] -> {error, {file_not_found, Key, File}};
		[]
		->
			Absolute = maps:from_list([{Key, filename:absname(File)} || {Key, File} <- Files]),
			{ok, maps:merge(Tls, Absolute)}
	end
.

%% ---------------------------------------------------------------------
%% gen_server callbacks: the server owns the listen sockets, the acceptors
%% and the route table
%% ---------------------------------------------------------------------

%% {error, Reason} makes start/1 return it and the process end normally,
%% so a failed start doesn't take a linked shell down with it.
-doc false.
-spec init({map(), map()}) -> {ok, #state{}} | {error, term()}.
init({Given, Opts = #{docroot := DocRoot, limits := #{drain_timeout := Drain}}})
->
	%% So a supervisor's shutdown reaches terminate/2, and acceptors that
	%% die arrive as messages.
	process_flag(trap_exit, true),
	case open_listeners(Opts) of
		{ok, Sockets}
		->
			case start_logging(Opts) of
				ok
				->
					%% Only this process writes routes; connection handlers read them.
					?ROUTES = ets:new(?ROUTES, [named_table, protected, set, {read_concurrency, true}]),
					insert_routes(Opts),
					%% Every open connection, so they can be counted and closed.
					?CONNS = ets:new(?CONNS, [named_table, public, set, {write_concurrency, true}]),
					%% Requests and failed logins per client per window, for rate_limit.
					?RATES = ets:new(?RATES, [named_table, public, set, {write_concurrency, true}]),
					%% Static file lookups, for file_cache.
					Concurrent = [{read_concurrency, true}, {write_concurrency, true}],
					?FILES = ets:new(?FILES, [named_table, public, set | Concurrent]),
					%% Gzipped static files, apart from the lookups so that a
					%% flood of 404s filling that cache can't throw these away.
					?GZIPS = ets:new(?GZIPS, [named_table, public, set | Concurrent]),
					self() ! sweep,
					self() ! sweep_uploads,
					twbs_metrics:init(),
					twbs_session:configure(maps:get(secret, Opts), maps:get(session, Opts)),
					Certs = cert_files(Opts),
					start_cert_watch(Certs),
					Listeners = [start_listener(Scheme, Port, LSock, Opts) || {Scheme, Port, LSock} <- Sockets],
					_ = [log_listener(Listener, Opts) || Listener <- Listeners],
					logger:notice("twbs serving ~ts", [DocRoot], ?LOG),
					warn_open_auth(Opts),
					State = #state{
						listeners = Listeners,
						drain_timeout = Drain,
						certs = Certs,
						given = Given,
						opts = Opts},
					{ok, State};
				{error, Reason}
				->
					_ = [close_socket(Scheme, LSock) || {Scheme, _Port, LSock} <- Sockets],
					{error, Reason}
			end;
		{error, Reason} -> {error, Reason}
	end
.

-doc false.
handle_call({add_route, Host, Key, Module}, _From, S)
->
	store_routes(Host, [{Key, Module} | twbs_router:route_list(Host)]),
	{reply, ok, S}
;
handle_call({remove_route, Host, Key}, _From, S)
->
	Routes = twbs_router:route_list(Host),
	case lists:keymember(Key, 1, Routes) of
		true
		->
			store_routes(Host, lists:keydelete(Key, 1, Routes)),
			{reply, ok, S};
		false -> {reply, {error, no_such_route}, S}
	end
;
handle_call({routes, Host}, _From, S)
->
	{reply, lists:sort([{twbs_router:route_path(Key), Module} || {Key, Module} <- twbs_router:route_list(Host)]), S}
;
handle_call(reload_certificates, _From, S = #state{certs = []}) -> {reply, {error, no_https}, S};
handle_call(reload_certificates, _From, S = #state{certs = Certs}) -> {reply, reload_certs(Certs), S};
handle_call({reconfigure, Changes}, _From, S = #state{given = Given, opts = Old})
->
	case options(maps:merge(Given, Changes)) of
		{ok, New}
		->
			case [Key || Key <- ?NOT_RELOADABLE, maps:get(Key, New) =/= maps:get(Key, Old)] of
				[] -> apply_options(Changes, Old, New, S#state{given = maps:merge(Given, Changes), opts = New});
				[Key | _] -> {reply, {error, {not_reloadable, Key}}, S}
			end;
		{error, Reason} -> {reply, {error, Reason}, S}
	end
;
handle_call(_Request, _From, S) -> {reply, {error, unknown_request}, S}.

%% The new contexts go to persistent_term, where acceptors and connections
%% read them; the route table, logging and the session secret follow.
apply_options(Changes, Old, New, S = #state{listeners = Listeners})
->
	Logging = [access_log, log_format, console_requests],
	case maps:with(Logging, New) =:= maps:with(Logging, Old) of
		true -> ok;
		false -> ok = start_logging(New)
	end,
	case maps:is_key(routes, Changes) orelse maps:is_key(hosts, Changes) of
		true
		->
			true = ets:delete_all_objects(?ROUTES),
			insert_routes(New);
		false -> ok
	end,
	twbs_session:configure(maps:get(secret, New), maps:get(session, New)),
	true = ets:delete_all_objects(?FILES),
	true = ets:delete_all_objects(?GZIPS),
	_ = [persistent_term:put(Key, context(Scheme, New)) || {Scheme, _Port, _LSock, _Acceptors, Key} <- Listeners],
	warn_open_auth(New),
	logger:notice("twbs reconfigured: ~p", [lists:sort(maps:keys(Changes))], ?LOG),
	{reply, ok, S}
.

insert_routes(#{routes := Routes, hosts := Hosts})
->
	store_routes(default, Routes),
	_ = [store_routes(Host, Some) || {Host, #{routes := Some}} <- maps:to_list(Hosts)],
	ok
.

%% One row per host, its routes best first, so that a request takes the
%% first one that matches (twbs_router:find_route/2). Of two routes with
%% the same path, the one earlier in the list stays.
store_routes(Host, [])
->
	true = ets:delete(?ROUTES, Host),
	ok
;
store_routes(Host, Routes)
->
	Ranked = [{twbs_router:rank(Key), Key, Module} || {Key, Module} <- lists:ukeysort(1, Routes)],
	true = ets:insert(?ROUTES, {Host, [{Key, Module} || {_, Key, Module} <- lists:reverse(lists:sort(Ranked))]}),
	ok
.

-doc false.
handle_cast(_Request, S) -> {noreply, S}.

-doc false.
handle_info({'EXIT', Pid, Reason}, S = #state{listeners = Listeners})
->
	case [Listener || Listener = {_, _, _, Acceptors, _} <- Listeners, lists:member(Pid, Acceptors)] of
		[] -> {noreply, S};
		[{Scheme, Port, _LSock, _Acceptors, _Ctx}] when Reason =:= normal
		->
			%% An acceptor only ends normally when its listen socket closed.
			{stop, {listen_socket_closed, Scheme, Port}, S};
		[Old = {Scheme, Port, LSock, Acceptors, Key}]
		->
			%% Killed, e.g. by a second code reload while it waited in old
			%% code: carry on with a new one on the current code.
			logger:warning("twbs: ~s acceptor on ~p died (~p), restarting", [Scheme, Port, Reason], ?LOG),
			Acceptor = twbs_acceptor:start_acceptor(Scheme, LSock, Key),
			New = {Scheme, Port, LSock, [Acceptor | lists:delete(Pid, Acceptors)], Key},
			{noreply, S#state{listeners = [replace(Listener, Old, New) || Listener <- Listeners]}}
	end
;
handle_info({check_certs, Stamps}, S = #state{certs = Certs})
->
	Now = cert_stamps(Certs),
	Next = case Now =:= Stamps of
		true -> Stamps;
		false
		->
			%% A failed reload keeps the old stamps, so it is tried again next
			%% time: a renewal may have written only one of the files so far.
			case reload_certs(Certs) of
				ok -> Now;
				{error, _} -> Stamps
			end
	end,
	_ = erlang:send_after(?CERT_CHECK, self(), {check_certs, Next}),
	{noreply, S}
;
handle_info(sweep_uploads, S = #state{opts = Opts})
->
	twbs_router:sweep_uploads(maps:get(upload_dir, Opts), twbs_router:stale_after(Opts)),
	_ = erlang:send_after(?UPLOAD_SWEEP, self(), sweep_uploads),
	{noreply, S}
;
%% Ended rate windows, every per seconds; with no rate limit, just a look
%% each minute in case reconfigure/1 turns one on.
handle_info(sweep, S = #state{opts = Opts})
->
	Next = case maps:get(rate_limit, Opts) of
		#{per := Per}
		->
			twbs_limits:sweep(Per),
			Per;
		false -> 60
	end,
	_ = erlang:send_after(Next * 1000, self(), sweep),
	{noreply, S}
;
handle_info(_Message, S) -> {noreply, S}.

%% For stop/0, proc_lib:stop/1, a supervisor's shutdown and a crash alike.
-doc false.
terminate(_Reason, #state{listeners = Listeners, drain_timeout = Drain}) -> shutdown(Listeners, Drain).

-doc false.
code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% Crash reports and sys:get_status/1 show the state without the token
%% hashes.
-doc false.
format_status(Status = #{state := S = #state{}})
->
	Status#{state := S#state{given = hidden, opts = hidden}}
;
format_status(Status) -> Status.

replace(Old, Old, New) -> New;
replace(Listener, _Old, _New) -> Listener.

%% ---------------------------------------------------------------------
%% Certificate reload. ssl keeps PEM files it has read in a cache;
%% clearing it makes the next handshakes read the files again.
%% ---------------------------------------------------------------------

cert_files(#{https := Tls}) when is_map(Tls)
->
	[File || Key <- [certfile, keyfile, cacertfile], {ok, File} <- [maps:find(Key, Tls)]]
;
cert_files(_Opts) -> [].

start_cert_watch([]) -> ok;
start_cert_watch(Certs) -> _ = erlang:send_after(?CERT_CHECK, self(), {check_certs, cert_stamps(Certs)}), ok.

cert_stamps(Certs) -> [filelib:last_modified(File) || File <- Certs].

%% Only once every file reads as PEM, so a half-written renewal isn't loaded.
reload_certs(Certs)
->
	case [File || File <- Certs, not pem_file(File)] of
		[]
		->
			ok = ssl:clear_pem_cache(),
			logger:notice("twbs: certificates reloaded", [], ?LOG),
			ok;
		[File | _]
		->
			logger:warning("twbs: certificates not reloaded, ~ts is not a readable PEM file", [File], ?LOG),
			{error, {bad_certificate_file, File}}
	end
.

pem_file(File)
->
	case file:read_file(File) of
		{ok, Pem} -> pem_entries(Pem) =/= [];
		{error, _} -> false
	end
.

pem_entries(Pem)
->
	try
		public_key:pem_decode(Pem)
	catch
		_:_ -> []
	end
.

%% The listener's context lives in persistent_term under Key, where
%% reconfigure/1 can change it for every connection at once.
start_listener(Scheme, Port, LSock, Opts = #{acceptors := Count})
->
	Key = {?MODULE, listener, Scheme, Port},
	persistent_term:put(Key, context(Scheme, Opts)),
	{Scheme, Port, LSock, [twbs_acceptor:start_acceptor(Scheme, LSock, Key) || _ <- lists:seq(1, Count)], Key}
.

log_listener({Scheme, Port, LSock, _Acceptors, _Key}, Opts)
->
	Address = listen_address(Scheme, LSock),
	logger:notice("twbs listening on ~s://~s:~p/~s", [Scheme, Address, Port, note(Scheme, Opts)], ?LOG)
.

%% "127.0.0.1", or "[::1]" as an IPv6 address is written in a URL.
listen_address(Scheme, LSock)
->
	case sockname(Scheme, LSock) of
		{ok, {Address, _Port}} when tuple_size(Address) =:= 8 -> ["[", inet:ntoa(Address), "]"];
		{ok, {Address, _Port}} -> inet:ntoa(Address);
		_ -> "?"
	end
.

sockname(http, LSock) -> inet:sockname(LSock);
sockname(https, LSock) -> ssl:sockname(LSock).

note(http, #{redirect := true}) -> " (redirects to https)";
note(_Scheme, #{ip := any}) -> " (open to the network)";
note(_Scheme, _Opts) -> "".

%% A protected path with no tokens can't be reached at all: say so.
warn_open_auth(#{auth := Auth})
->
	Message = "twbs: no tokens for ~s, so every request there gets 401",
	_ = [logger:warning(Message, [twbs_router:route_path(Key)], ?LOG) || {Key, []} <- Auth],
	ok
.

open_listeners(Opts = #{port := Port, https := Https})
->
	case listen_all(http, Port, Opts) of
		{ok, Http}
		->
			case listen_all(https, Https, Opts) of
				{ok, Tls} -> {ok, Http ++ Tls};
				TlsError
				->
					_ = [close_socket(Scheme, LSock) || {Scheme, _Port, LSock} <- Http],
					TlsError
			end;
		HttpError -> HttpError
	end
.

%% One listen socket per address: IPv4, and for loopback and any IPv6 as
%% well. There IPv6 is a bonus: on a machine without it, twbs carries on
%% with IPv4 and logs why.
listen_all(http, false, _Opts) -> {ok, []};
listen_all(https, undefined, _Opts) -> {ok, []};
listen_all(Scheme, Config, Opts = #{ip := Ip})
->
	case ensure_ssl(Scheme) of
		ok -> listen_addresses(Scheme, Config, addresses(Ip), Opts, []);
		Error -> Error
	end
.

listen_addresses(_Scheme, _Config, [], _Opts, Acc) -> {ok, lists:reverse(Acc)};
listen_addresses(Scheme, Config, [{Address, Need} | Rest], Opts, Acc)
->
	Port = port_of(Scheme, Config),
	case listen_one(Scheme, Port, Address, Config, Opts) of
		{ok, LSock} -> listen_addresses(Scheme, Config, Rest, Opts, [{Scheme, Port, LSock} | Acc]);
		{error, Reason} when Need =:= optional
		->
			logger:warning("twbs: not listening on ~s port ~p: ~p", [inet:ntoa(Address), Port, Reason], ?LOG),
			listen_addresses(Scheme, Config, Rest, Opts, Acc);
		{error, Reason}
		->
			_ = [close_socket(Opened, LSock) || {Opened, _Port, LSock} <- Acc],
			{error, {listen_failed, Port, Reason}}
	end
.

addresses(loopback) -> [{{127, 0, 0, 1}, required}, {{0, 0, 0, 0, 0, 0, 0, 1}, optional}];
addresses(any) -> [{{0, 0, 0, 0}, required}, {{0, 0, 0, 0, 0, 0, 0, 0}, optional}];
addresses(Ip) -> [{Ip, required}].

port_of(http, Port) -> Port;
port_of(https, #{port := Port}) -> Port.

listen_one(http, Port, Address, _Port, Opts) -> gen_tcp:listen(Port, socket_options(Address, Opts));
listen_one(https, Port, Address, Tls, Opts) -> ssl:listen(Port, socket_options(Address, Opts) ++ ssl_options(Tls)).

ensure_ssl(http) -> ok;
ensure_ssl(https)
->
	case application:ensure_all_started(ssl) of
		{ok, _} -> ok;
		{error, Reason} -> {error, {ssl_not_started, Reason}}
	end
.

close_socket(http, LSock) -> gen_tcp:close(LSock);
close_socket(https, LSock) -> ssl:close(LSock).

%% Sockets are raw: twbs_conn parses requests itself, and caps each line.
%%
%% On Windows another program may bind a more specific address on a port
%% that is already in use (127.0.0.1:8080 while twbs has 0.0.0.0:8080) and
%% take over that traffic; exclusiveaddruse stops it. Linux doesn't allow
%% it at all. macOS allows it only to programs of the same user, which
%% could interfere with twbs anyway, and has no option to stop it.
socket_options(Address, _Opts)
->
	Family = case tuple_size(Address) of
		4 -> [inet];
		8 -> [inet6, {ipv6_v6only, true}]
	end,
	Exclusive = case os:type() of
		{win32, _} -> [{exclusiveaddruse, true}];
		_ -> []
	end,
	Family ++ [{ip, Address} | ?SOCK_OPTS] ++ Exclusive
.

%% ---------------------------------------------------------------------
%% Logging. twbs's events go to a console handler of its own, one plain
%% line each, instead of the default handler's "=NOTICE REPORT====" blocks;
%% the default handler is told to leave domain [twbs] alone. With
%% access_log set, a file handler collects the [twbs, access] events.
%% ---------------------------------------------------------------------

start_logging(Opts = #{access_log := AccessLog, log_format := Format})
->
	stop_logging(),
	Console = #{
		config => #{type => standard_io},
		filters => console_filters(console_requests(Opts)),
		filter_default => stop,
		formatter => {twbs_log, #{format => Format}}},
	ok = logger:add_handler(?CONSOLE_HANDLER, logger_std_h, Console),
	_ = logger:add_handler_filter(default, ?DEFAULT_FILTER, {fun logger_filters:domain/2, {stop, sub, [twbs]}}),
	start_access_log(AccessLog, Format)
.

%% The console shows twbs's messages, and the request lines too unless
%% access_log has them: printing a line per request is a good part of
%% what a small request costs. console_requests can say otherwise; options
%% from before a code upgrade may not have it.
console_filters(true) -> [{twbs, {fun logger_filters:domain/2, {log, sub, [twbs]}}}];
console_filters(false)
->
	[{no_access, {fun logger_filters:domain/2, {stop, equal, [twbs, access]}}} | console_filters(true)]
.

console_requests(Opts = #{access_log := AccessLog})
->
	case maps:get(console_requests, Opts, auto) of
		auto -> AccessLog =:= false;
		On -> On
	end
.

start_access_log(false, _Format) -> ok;
start_access_log(File, Format)
->
	Path = unicode:characters_to_list(File),
	ok = filelib:ensure_dir(Path),
	Handler = #{
		config => #{file => Path, max_no_bytes => 10485760, max_no_files => 5},
		filters => [{access, {fun logger_filters:domain/2, {log, equal, [twbs, access]}}}],
		filter_default => stop,
		formatter => {twbs_log, #{format => Format, time => true}}},
	case logger:add_handler(?ACCESS_HANDLER, logger_std_h, Handler) of
		ok -> ok;
		{error, Reason} -> {error, {access_log, Path, Reason}}
	end
.

stop_logging()
->
	_ = logger:remove_handler(?ACCESS_HANDLER),
	_ = logger:remove_handler(?CONSOLE_HANDLER),
	_ = logger:remove_handler_filter(default, ?DEFAULT_FILTER),
	ok
.

%% TLS 1.2 and 1.3 only, with the suites cipher_suites/0 keeps, and the
%% server's order winning so a client can't pick a weaker one by listing it
%% first (RFC 9846, E.5). Renegotiation is a whole new handshake that an
%% HTTP/1.1 server never needs, so clients can't ask for one. ALPN settles
%% on HTTP/1.1, so clients that would rather speak HTTP/2 know not to try
%% it here. log_level hides the notice ssl logs for every client that gives
%% up on a handshake (browsers do it all the time with self-signed
%% certificates); real problems still show.
ssl_options(Tls = #{certfile := CertFile, keyfile := KeyFile})
->
	Fixed = [
		{certfile, CertFile},
		{keyfile, KeyFile},
		{versions, ['tlsv1.3', 'tlsv1.2']},
		{ciphers, cipher_suites()},
		{honor_cipher_order, true},
		{client_renegotiation, false},
		{alpn_preferred_protocols, [<<"http/1.1">>]},
		{log_level, warning}],
	Optional = [{Key, Value} || Key <- [cacertfile, password], {ok, Value} <- [maps:find(Key, Tls)]],
	Fixed ++ Optional
.

%% OTP's default suites, strongest first, less those twbs doesn't want: in
%% TLS 1.3 CCM_8, whose 8-byte tag is meant for small devices; in TLS 1.2
%% all but ECDHE with AES-GCM or ChaCha20, so every key exchange has
%% forward secrecy (RFC 9846, E.5).
cipher_suites() -> [Suite || Suite <- ssl:cipher_suites(default, 'tlsv1.3'), strong_suite(Suite)].

strong_suite(#{key_exchange := any, cipher := Cipher}) -> Cipher =/= aes_128_ccm_8;
strong_suite(#{key_exchange := Exchange, cipher := Cipher})
->
	lists:member(Exchange, [ecdhe_ecdsa, ecdhe_rsa])
		andalso lists:member(Cipher, [aes_128_gcm, aes_256_gcm, chacha20_poly1305])
.

%% What a connection handler needs to know about the port it came in on.
context(Scheme, Opts)
->
	Keys = [
		docroot, openapi, validate, max_connections, auth, cors, limits, security_headers, csp, coop, coep, corp,
		permissions_policy, hsts, trusted_proxies, rate_limit, compress, health, metrics, validate_responses, upload_dir, middleware,
		cache_control, file_cache],
	Hosts = maps:map(fun without_routes/2, maps:get(hosts, Opts)),
	Shared0 = (maps:with(Keys, Opts))#{hosts => Hosts},
	Shared = Shared0#{middleware := builtin_middleware(Opts) ++ maps:get(middleware, Opts)},
	Shared#{scheme => Scheme, redirect => redirect_port(Scheme, Opts)}
.

%% A host's routes live in the route table, like the others.
without_routes(_Host, Settings) -> maps:remove(routes, Settings).

%% Sessions, then CSRF checks, ahead of the user's own middleware.
builtin_middleware(#{session := Session, csrf := Csrf})
->
	[{twbs_session, []} || Session =/= false] ++ [{twbs_csrf, []} || Csrf]
.

redirect_port(http, #{redirect := true, https := #{port := TlsPort}}) -> TlsPort;
redirect_port(_Scheme, _Opts) -> false.

close_listeners(Listeners) -> lists:foreach(fun close_listener/1, Listeners).

close_listener({http, _Port, LSock, _Acceptors, _Key}) -> gen_tcp:close(LSock);
close_listener({https, _Port, LSock, _Acceptors, _Key}) -> ssl:close(LSock).

%% Stop accepting, let requests in progress finish (up to Drain ms), close
%% every connection and drop the tables. The registered name goes when the
%% process ends, which gen_server:stop/1 waits for.
shutdown(Listeners, Drain)
->
	close_listeners(Listeners),
	Deadline = twbs_conn:deadline(Drain),
	wait_for_acceptors(Listeners, Deadline),
	%% Connections waited for answer with Connection: close, so clients
	%% don't try to send another request on them.
	Now = erlang:monotonic_time(millisecond),
	_ = [Pid ! ?STOPPING || {Pid, State, _} <- ets:tab2list(?CONNS), waited_for(State, Now)],
	drain(Deadline),
	ets:delete(?CONNS),
	ets:delete(?ROUTES),
	ets:delete(?RATES),
	ets:delete(?FILES),
	ets:delete(?GZIPS),
	_ = [persistent_term:erase(Key) || {_Scheme, _Port, _LSock, _Acceptors, Key} <- Listeners],
	twbs_session:forget(),
	logger:notice("twbs stopped", [], ?LOG),
	stop_logging()
.

%% An acceptor may be handing a connection over as its listen socket
%% closes: once they have all ended, every connection is in the table.
wait_for_acceptors(Listeners, Deadline)
->
	await_down([monitor(process, Pid) || {_, _, _, Acceptors, _} <- Listeners, Pid <- Acceptors], Deadline)
.

await_down([], _Deadline) -> ok;
await_down([Ref | Refs], Deadline)
->
	receive
		{'DOWN', Ref, process, _, _} -> await_down(Refs, Deadline)
	after twbs_conn:time_left(Deadline)
		->
			_ = [demonitor(Left, [flush]) || Left <- [Ref | Refs]],
			ok
	end
.

%% Idle connections are closed at once. Busy ones get until Deadline to
%% finish the request they are on, and new ones to send their first,
%% unless they have been quiet for NEW_PATIENCE. Then everything left is
%% closed.
drain(Deadline)
->
	Now = erlang:monotonic_time(millisecond),
	Conns = ets:tab2list(?CONNS),
	_ = [exit(Pid, shutdown) || {Pid, State, _} <- Conns, not waited_for(State, Now)],
	Busy = [Pid || {Pid, State, _} <- Conns, waited_for(State, Now), is_process_alive(Pid)],
	case Busy =:= [] orelse twbs_conn:time_left(Deadline) =:= 0 of
		true
		->
			_ = [exit(Pid, shutdown) || {Pid, _, _} <- ets:tab2list(?CONNS)],
			ok;
		false
		->
			timer:sleep(min(50, twbs_conn:time_left(Deadline))),
			drain(Deadline)
	end
.

waited_for(busy, _Now) -> true;
waited_for({new, Since}, Now) -> Now - Since < ?NEW_PATIENCE;
waited_for(_Idle, _Now) -> false.

%% Each connection notes whether it is waiting for a request or busy with one.
-doc false.
mark(State) -> catch ets:update_element(?CONNS, self(), {2, State}).

%% ---------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------

%% priv/www next to the ebin twbs.beam was loaded from, so it works
%% whichever directory erl was started in, under rebar3's _build and in a
%% release (lib/twbs-Vsn/priv/www) alike.
default_docroot()
->
	case code:which(?MODULE) of
		Beam when is_list(Beam)
		->
			AppDir = filename:dirname(filename:dirname(filename:absname(Beam))),
			filename:join([AppDir, "priv", "www"]);
		_ -> filename:absname("priv/www")
	end
.
