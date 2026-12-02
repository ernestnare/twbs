-module(twbs).

%% A small HTTP/1.1 and HTTPS server: static files plus dynamic handler
%% modules.
%%
%%   twbs:start().                    % port 8080, serves ../www next to ebin/
%%   twbs:start(Port).
%%   twbs:start(Port, DocRoot).
%%   twbs:start(Options).             % see below
%%   twbs:stop().
%%
%% start/0,1,2 do not link to the caller, so a crash in the shell does not
%% take the server down. start_link/0,1,2 take the same arguments but link
%% to the caller; use them from a supervisor.
%%
%% Options (a map, every key optional)
%% -------
%%   port     => 8080 | false     plain HTTP port; false for HTTPS only
%%   docroot  => "www"            where static files come from
%%   https    => #{port       => 8443,          (default 8443)
%%                 certfile   => "cert.pem",    (required)
%%                 keyfile    => "key.pem",     (required)
%%                 cacertfile => "chain.pem",   (intermediate certificates)
%%                 password   => "..."}         (if the key is encrypted)
%%   redirect => true             plain HTTP answers every request with a
%%                                redirect to the HTTPS port
%%   routes   => [{"/api/users", users_api}]
%%                                routes to add at start, so they come back
%%                                when a supervisor restarts the server
%%   openapi  => #{title => "My API", version => "1.0", description => "..."}
%%                                info for /openapi.json; false turns off
%%                                /openapi.json and /docs
%%   validate => true | false     check requests against the handler's
%%                                openapi/0 before calling it (default true)
%%   max_connections => 1024      open connections allowed at once; past it,
%%                                new ones get 503 (HTTP) or are closed (HTTPS)
%%   ip       => loopback | any | {192,168,1,10}
%%                                address to listen on; loopback (the default)
%%                                means only this computer can connect. loopback
%%                                and any cover IPv6 too (::1 and ::) where the
%%                                machine has it
%%   auth     => [{"/api", ["token1", "token2"]}, {"/admin", {env, "ADMIN_TOKENS"}}]
%%                                paths that need "Authorization: Bearer <token>";
%%                                {env, Name} reads comma-separated tokens from
%%                                an environment variable at start
%%   cors     => #{origins => any | ["https://app.example.com"], max_age => 600}
%%                                let browser pages from those origins call the
%%                                server (default false: no CORS headers)
%%   access_log => "log/access.log"
%%                                one line per request, rotated at 10 MB
%%                                (default false)
%%   limits   => #{max_body => 1048576,        bytes in a request body
%%                 max_upload => 1048576,     a bigger body, up to this, is written
%%                                            to a temp file for a handler: see
%%                                            body_file below
%%                 max_client_connections => 64
%%                                            open at once from one address (IPv6:
%%                                            one /64); more get 503. Trusted
%%                                            proxies aren't limited
%%                 max_header_size => 32768,  request line and headers (431/414)
%%                 max_headers => 100,
%%                 idle_timeout => 30000,     ms between requests
%%                 header_timeout => 10000,   ms from request line to last header
%%                 body_timeout => 60000,     ms for the whole body
%%                 drain_timeout => 3000,     ms on stop for requests in progress
%%                 handler_timeout => 30000}  ms for a handler's answer, then 504
%%                                only the ones given change
%%   security_headers => true     nosniff, X-Frame-Options, frame-ancestors
%%                                and Referrer-Policy on every response
%%                                (a handler's own value wins)
%%   hsts     => 31536000         Strict-Transport-Security max-age over
%%                                HTTPS (default false: off, as a self-signed
%%                                localhost certificate and HSTS don't mix)
%%   trusted_proxies => [{127,0,0,1}, {{10,0,0,0}, 8}]
%%                                reverse proxies in front (addresses or
%%                                networks): from them, X-Forwarded-For gives
%%                                the client and X-Forwarded-Proto the scheme
%%                                (default []: both headers ignored)
%%   rate_limit => #{requests => 600, per => 60, auth_failures => 10}
%%                                per client per window of per seconds: more
%%                                requests get 429 with Retry-After, and after
%%                                auth_failures 401s so does a good token
%%                                (default false; /healthz is never limited).
%%                                An IPv6 client is counted by its /64.
%%   compress => true             gzip handler answers of 1 KB or more in a
%%                                text type for clients that accept it
%%   health   => true             GET /healthz answers 200 "ok"
%%   metrics  => false            GET /metrics in Prometheus' text format, see
%%                                twbs_metrics.erl; an auth prefix covering
%%                                /metrics applies to it
%%   validate_responses => false  log handler answers that don't match their
%%                                OpenAPI description (twbs_validate.erl)
%%   upload_dir => "%TEMP%/twbs_uploads"
%%                                where uploads over max_body are written;
%%                                upload_* files there untouched for an hour
%%                                are removed at start and every hour
%%
%%   twbs:start(#{https => #{certfile => "certs/cert.pem", keyfile => "certs/key.pem"}}).
%%
%% Relative file names are taken from the directory erl was started in.
%% Both ports share the same routes and static files.
%%
%% Dynamic content
%% ---------------
%%   twbs:add_route("/demo", twbs_demo).   % /demo and everything under it
%%   twbs:remove_route("/demo").
%%   twbs:routes().
%%
%% A handler module exports handle/1. It gets a request map:
%%
%%   #{method       => 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE' | ...
%%                     (HEAD arrives as 'GET' and twbs drops the body;
%%                      unusual methods arrive as binaries, e.g. <<"PURGE">>)
%%     scheme       => http | https
%%     path         => <<"/demo/hello/Ada">> (as sent, still percent-encoded)
%%     path_info    => [<<"hello">>, <<"Ada">>] (decoded segments after the route)
%%     query        => [{<<"name">>, <<"Ada">>}]
%%     query_string => <<"name=Ada">>
%%     headers      => [{<<"content-type">>, <<"...">>}]  (names in lower case)
%%     body         => <<"...">>
%%     peer         => {{127,0,0,1}, 51234}
%%     client       => {127,0,0,1}     (the peer, or from X-Forwarded-For
%%                                       behind a trusted proxy)
%%     version      => {1, 1}
%%     body_file    => "C:/.../upload_..." (only for a body over max_body;
%%                                       body is <<>> then)
%%     params       => #{<<"id">> => 42}         (only after validation)
%%     json         => #{<<"name">> => <<"Ada">>} (only after validation of a JSON body)
%%     form         => #{<<"title">> => ...}     (only after validation of form data,
%%     parts        => [Part]                     see twbs_validate.erl)}
%%
%% and returns {Status, [{HeaderName, Value}], Body}, where Body is iodata
%% and Status is 200..599. If handle/1 crashes or returns anything else,
%% the client gets a 500. Routes added with add_route/2 last until the
%% server stops; the routes option brings its routes back on every start.
%% twbs_sup runs twbs and users_api under a supervisor.
%%
%% Streaming: Body may be {stream, fun produce/1}. After the head is sent,
%% produce(Stream) runs in the connection process and sends the body with
%% twbs:send_chunk(Stream, Data); the body ends when it returns (chunked
%% for HTTP/1.1, then the connection stays open). twbs:sse(fun produce/1)
%% gives a Server-Sent Events answer, whose producer sends events with
%% twbs:send_event(Stream, #{data => ..., event => ..., id => ...}).
%% When the server stops, a producer waiting in receive gets the message
%% {twbs, stopping}, and one that doesn't can ask twbs:stopping(); either
%% way it should return, or the stream is cut off after drain_timeout.
%%
%% WebSockets: return twbs_ws:upgrade(Req, CallbackModule, Arg); see
%% twbs_ws.erl.
%%
%% Uploads: a body over max_body, up to max_upload, isn't read with the
%% request. Once the request reaches a handler (past the rate limit and
%% auth, so 100-continue clients send nothing before that), it is written
%% to a file in upload_dir that the handler gets as body_file, and the
%% connection closes after the answer. twbs_multipart:parse(Req) reads
%% form data from the body or the file. Move or read the files in
%% handle/1: they are deleted after it answers.
%%
%% OpenAPI
%% -------
%%   GET /openapi.json   OpenAPI 3.1 description of every routed handler
%%                       that exports openapi/0
%%   GET /docs           Swagger UI for it (loaded from cdn.jsdelivr.net)
%%
%% openapi/0 returns #{paths => #{<<"/">> => ..., <<"/{id}">> => ...},
%% components => #{schemas => #{...}}}, with paths relative to wherever
%% the module is routed: twbs adds the route prefix, so moving a handler to
%% another path moves its spec with it. Text must be binaries (<<"...">>):
%% the json encoder turns a "string" into a list of numbers. Atoms become
%% strings, except true, false and null. See users_api:openapi/0.
%%
%% With validate on, twbs checks each request to such a handler against
%% the operation it matches (parameters, Content-Type, JSON body) and
%% answers 400, 415 or 422 itself when it doesn't fit; see
%% twbs_validate.erl. Paths and methods the description doesn't list go
%% to the handler unchecked.
%%
%% Request bodies may use Content-Length or chunked encoding, up to 1 MB
%% (max_body); bigger Content-Length bodies up to max_upload go to handlers
%% as a file, see Uploads above.
%% Errors twbs answers itself (400, 404, 413, 500, ...) are JSON when the
%% request's Accept or Content-Type mentions json, and HTML otherwise.
%% See users_api.erl for a REST example.
%%
%% Time limits: a connection may sit idle for 30 s between requests; once
%% the request line is in, all headers must follow within 10 s and the
%% body within 60 s, or the client gets 408.
%%
%% Security
%% --------
%% Listening on loopback keeps other machines out; ip => any opens the
%% server to the network. Paths under an auth prefix need a bearer token,
%% or get 401 with WWW-Authenticate; /openapi.json marks them so Swagger UI
%% shows an Authorize button. CORS preflight requests (OPTIONS with an
%% Origin) are answered by twbs before auth, as browsers send them without
%% tokens.
%%
%% Static files
%% ------------
%% Files are streamed, never read whole into memory (sendfile over plain
%% HTTP). Every file gets an ETag and Last-Modified, with Cache-Control:
%% no-cache, so browsers revalidate and get a short 304 when nothing
%% changed. A single "Range: bytes=..." gets 206 (or 416 when it is past
%% the end). Text files between 1 KB and 1 MB are gzipped for clients
%% that accept it.
%%
%% Health, metrics and certificates
%% --------------------------------
%%   GET /healthz       200 "ok" while the server runs (health option)
%%   GET /metrics       request counts, durations, bytes and open
%%                      connections for Prometheus (metrics option)
%%   twbs:reload_certificates()
%%                      new HTTPS connections use the certificate files as
%%                      they are now; the server also looks for changed
%%                      files every 30 s, so a renewal needs no restart
%%
%% Logging
%% -------
%% Messages go through logger (domain [twbs]); one notice per request goes
%% to domain [twbs, access], which the access_log file handler collects. To
%% keep requests out of the shell:
%%   logger:add_handler_filter(default, no_access, {fun logger_filters:domain/2, {stop, equal, [twbs, access]}}).
%%
%% The server process
%% ------------------
%% A gen_server registered as twbs. It opens the listen sockets, starts one
%% acceptor per socket, owns the route table, and answers add_route,
%% remove_route and routes. Requests never pass through it: each
%% connection has a process of its own.
%%
%% Being a gen_server it waits inside OTP's gen_server module, so reloading
%% twbs never kills it, and sys:get_state(twbs), sys:trace(twbs, true),
%% sys:suspend/1 and release upgrades work. An acceptor that a reload kills
%% is started again on the new code. Connections busy in old code when it
%% is purged are closed; clients just reconnect. stop/0, proc_lib:stop/1
%% and a supervisor's shutdown all go through terminate/2, which closes
%% every open connection.

-behaviour(gen_server).

-export([start/0, start/1, start/2,
         start_link/0, start_link/1, start_link/2,
         stop/0,
         add_route/2, remove_route/1, routes/0,
         reload_certificates/0,
         send_chunk/2, sse/1, send_event/2, stopping/0]).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3, format_status/1]).

%% Started with ?MODULE as the module, so that running acceptors and
%% connections move on to newly loaded code. Not for use from outside.
-export([accept_loop/3, connection/2, refused/1, client_loop/2, handler_worker/5]).

-include_lib("kernel/include/file.hrl").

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
	ip => loopback | any | inet:ip_address(),
	auth => [{iodata(), [iodata()] | {env, string()}}],
	cors => #{origins => any | [iodata()], max_age => non_neg_integer()} | false,
	access_log => file:filename_all() | false,
	limits => #{atom() => pos_integer()},
	security_headers => boolean(),
	hsts => non_neg_integer() | false,
	trusted_proxies => [inet:ip_address() | {inet:ip_address(), non_neg_integer()}],
	rate_limit => #{requests => pos_integer(), per => pos_integer(), auth_failures => pos_integer()} | false,
	compress => boolean(),
	health => boolean(),
	metrics => boolean(),
	validate_responses => boolean(),
	upload_dir => file:filename_all()}.

-type https_options() :: #{
	port => inet:port_number(),
	certfile := file:filename_all(),
	keyfile := file:filename_all(),
	cacertfile => file:filename_all(),
	password => string()}.

%% What a handler's handle/1 gets; see the comment at the top.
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
	upload => {conn(), non_neg_integer()},
	params => #{binary() => term()},
	json => term()}.

%% What a handler returns. Status must be 200..599. With {stream, Producer}
%% as the body, Producer(Stream) is called once the head has been sent and
%% writes the body with send_chunk/2 or send_event/2; the body ends when it
%% returns. A 101 with a websocket body comes from twbs_ws:upgrade/3,4.
-type response() :: {100..599, [{iodata(), iodata()}], body()}.
-type body() :: iodata() | {stream, fun((stream()) -> term())} | {websocket, module(), term(), twbs_ws:options()}.

-type conn() :: {gen_tcp, inet:socket()} | {ssl, ssl:sslsocket()}.
-opaque stream() :: {twbs_stream, conn(), chunked | close}.

%% A Server-Sent Event; a bare iodata() is the same as #{data => Data}.
-type event() :: iodata() | #{
	data => iodata(),
	event => iodata(),
	id => iodata(),
	retry => non_neg_integer(),
	comment => iodata()}.

%% listeners: [{Scheme, Port, ListenSocket, Acceptor, Ctx}]
-record(state, {
	listeners = [] :: list(),
	drain_timeout = 0 :: non_neg_integer(),
	certs = [] :: [file:filename_all()]}).

-define(DEFAULT_PORT, 8080).
-define(DEFAULT_TLS_PORT, 8443).
-define(DEFAULT_MAX_CONNECTIONS, 1024).
-define(GZIP_MIN, 1024).             % smaller text files aren't worth gzipping
-define(GZIP_MAX, 1048576).          % bigger ones are streamed as they are
-define(FILE_CHUNK, 65536).          % reads when streaming over TLS
-define(UNIX_EPOCH, 62167219200).    % gregorian seconds at 1970-01-01
-define(ACCESS_HANDLER, twbs_access_log).
-define(CONSOLE_HANDLER, twbs_console).
-define(DEFAULT_FILTER, twbs_elsewhere).
-define(LOG, #{domain => [twbs]}).
-define(CORS_EXPOSE, "Location, ETag, Content-Range").
-define(BEARER_SCHEME, #{bearerAuth => #{type => http, scheme => bearer}}).
-define(HTTP_METHODS, [
	<<"get">>, <<"put">>, <<"post">>, <<"delete">>,
	<<"options">>, <<"head">>, <<"patch">>, <<"trace">>]).
-define(ACCESS, #{domain => [twbs, access]}).
-define(OPTION_ORDER, [
	https, docroot, port, redirect, routes, openapi, validate, max_connections,
	ip, auth, cors, access_log, limits, security_headers, hsts,
	trusted_proxies, rate_limit, compress, health, metrics, validate_responses, upload_dir]).
-define(SOCK_OPTS, [binary, {packet, http_bin}, {active, false}, {reuseaddr, true}]).
-define(HANDSHAKE_TIMEOUT, 10000).
-define(LINGER_TIMEOUT, 2000).       % draining a client before closing

%% Defaults for the limits option.
-define(LIMITS, #{
	max_body => 1048576,             % 1 MB
	max_upload => 1048576,           % bigger bodies up to this go to handlers as a file
	max_client_connections => 64,    % open at once from one client (an IPv6 /64)
	max_header_size => 32768,        % request line and headers together
	max_headers => 100,
	idle_timeout => 30000,           % waiting for the next request
	header_timeout => 10000,         % request line in -> all headers in
	body_timeout => 60000,           % headers in -> whole body in
	drain_timeout => 3000,           % on stop: for requests in progress to finish
	handler_timeout => 30000}).      % for a handler's answer, then 504

-define(SECURITY_HEADERS, [
	{"X-Content-Type-Options", "nosniff"},
	{"X-Frame-Options", "DENY"},
	{"Content-Security-Policy", "frame-ancestors 'none'"},
	{"Referrer-Policy", "strict-origin-when-cross-origin"}]).
-define(CALL_TIMEOUT, 5000).
-define(ROUTES, twbs_routes).
-define(CONNS, twbs_connections).
-define(RATES, twbs_rates).
-define(CERT_CHECK, 30000).          % ms between looks at the certificate files
-define(STREAM_BYTES, twbs_stream_bytes).
-define(UPLOAD_SWEEP, 3600000).      % ms between looks for forgotten upload files
-define(STALE_UPLOAD, 3600000).      % ms untouched before such a file is forgotten
-define(STOPPING, {twbs, stopping}). % sent to busy connections when the server stops
-define(STOPPING_FLAG, twbs_stopping).
-define(OPENAPI_INFO, #{title => <<"twbs">>, version => <<"0.1.0">>}).
-define(SWAGGER_UI, "https://cdn.jsdelivr.net/npm/swagger-ui-dist@5.17.14").

%% Subresource Integrity: the browser refuses either file if it isn't
%% exactly version 5.17.14 as published. Hashes from jsDelivr's package data;
%% change them together with the version above.
-define(SWAGGER_CSS_HASH, "sha256-QBcPDuhZ0X+SExunBzKaiKBw5PZodNETZemnfSMvYRc=").
-define(SWAGGER_JS_HASH, "sha256-wuSp7wgUSDn/R8FCAgY+z+TlnnCk5xVKJr1Q2IDIi6E=").

%% ---------------------------------------------------------------------
%% API
%% ---------------------------------------------------------------------

-spec start() -> {ok, pid()} | {error, term()}.
start() -> start(#{}).

-spec start(inet:port_number() | options()) -> {ok, pid()} | {error, term()}.
start(Port) when is_integer(Port) -> start(#{port => Port});
start(Opts) when is_map(Opts) -> start_server(start, Opts).

-spec start(inet:port_number(), file:filename_all()) -> {ok, pid()} | {error, term()}.
start(Port, DocRoot) -> start(#{port => Port, docroot => DocRoot}).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() -> start_link(#{}).

-spec start_link(inet:port_number() | options()) -> {ok, pid()} | {error, term()}.
start_link(Port) when is_integer(Port) -> start_link(#{port => Port});
start_link(Opts) when is_map(Opts) -> start_server(start_link, Opts).

-spec start_link(inet:port_number(), file:filename_all()) -> {ok, pid()} | {error, term()}.
start_link(Port, DocRoot) -> start_link(#{port => Port, docroot => DocRoot}).

start_server(How, Opts)
->
	case options(Opts) of
		{ok, Full}
		->
			case gen_server:How({local, ?MODULE}, ?MODULE, Full, []) of
				{error, {already_started, _Pid}} -> {error, {already_running, ?MODULE}};
				Result -> Result
			end;
		Error -> Error
	end
.

%% Returns once the server has closed its ports and connections and is
%% gone, so a new one can start straight away.
-spec stop() -> ok | {error, not_running}.
stop()
->
	try
		gen_server:stop(?MODULE)
	catch
		exit:noproc -> {error, not_running}
	end
.

%% Send every request whose path starts with Prefix to Module:handle/1.
%% The longest matching prefix wins, and routes win over static files.
-spec add_route(iodata(), module()) -> ok | {error, term()}.
add_route(Prefix, Module)
->
	case check_handler(Module) of
		ok -> call({add_route, route_key(Prefix), Module});
		Error -> Error
	end
.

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

-spec remove_route(iodata()) -> ok | {error, no_such_route | not_running | term()}.
remove_route(Prefix) -> call({remove_route, route_key(Prefix)}).

-spec routes() -> [{binary(), module()}] | {error, not_running | term()}.
routes() -> call(routes).

%% Makes new HTTPS connections use the certificate and key files as they
%% are now, e.g. after a renewal; connections already open keep the old
%% ones. The server also does this by itself within ?CERT_CHECK ms of the
%% files changing.
-spec reload_certificates() -> ok | {error, not_running | no_https | {bad_certificate_file, file:filename_all()}}.
reload_certificates() -> call(reload_certificates).

%% Sends part of a streamed body. {error, _} once the client has gone, so
%% the producer should stop then.
-spec send_chunk(stream(), iodata()) -> ok | {error, term()}.
send_chunk({twbs_stream, Conn, Framing}, Data)
->
	case iolist_size(Data) of
		%% An empty chunk would end the body.
		0 -> ok;
		Size
		->
			count_stream_bytes(Size),
			case Framing of
				chunked -> sock_send(Conn, [integer_to_list(Size, 16), "\r\n", Data, "\r\n"]);
				close -> sock_send(Conn, Data)
			end
	end
.

%% A Server-Sent Events response; Producer sends the events with
%% send_event/2. A client that has gone is only noticed when a send
%% fails, so a producer that waits a long time between events should send
%% #{comment => "ping"} now and then.
-spec sse(fun((stream()) -> term())) -> response().
sse(Producer) when is_function(Producer, 1)
->
	Headers = [
		{"Content-Type", "text/event-stream"},
		{"Cache-Control", "no-store"},
		{"X-Accel-Buffering", "no"}],
	{200, Headers, {stream, Producer}}
.

%% For a stream producer or a WebSocket callback, in the connection
%% process: true once the server is stopping. A producer that waits in
%% receive gets the message {twbs, stopping} instead, and should match it
%% and return; otherwise the stream is cut off after drain_timeout.
-spec stopping() -> boolean().
stopping() -> draining().

-spec send_event(stream(), event()) -> ok | {error, term()}.
send_event(Stream, Event) when is_map(Event) -> send_chunk(Stream, [event_lines(Event), "\n"]);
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
		ip => loopback,
		auth => [],
		cors => false,
		access_log => false,
		limits => #{},
		security_headers => true,
		hsts => false,
		trusted_proxies => [],
		rate_limit => false,
		compress => true,
		health => true,
		metrics => false,
		validate_responses => false,
		upload_dir => default_upload_dir()},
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
check_option(limits, Limits, _Opts) when is_map(Limits) -> limits_options(Limits);
check_option(security_headers, On, _Opts) when is_boolean(On) -> {ok, On};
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
		{ok, Tokens} -> auth_entries(Rest, [{route_key(Prefix), [token_hash(Token) || Token <- Tokens]} | Acc]);
		error -> {error, {bad_auth_tokens, Prefix}}
	end
;
auth_entries(_Auth, _Acc) -> {error, {bad_option, auth}}.

%% A list of tokens, or {env, Name} for a comma-separated list in an
%% environment variable (none if it isn't set).
tokens({env, Name}) when is_list(Name)
->
	case os:getenv(Name) of
		false -> {ok, []};
		Value -> {ok, [Token || Token <- [string:trim(Part) || Part <- string:lexemes(Value, ",")], Token =/= ""]}
	end
;
tokens(Tokens) when is_list(Tokens)
->
	case lists:all(fun is_text/1, Tokens) of
		true -> {ok, Tokens};
		false -> error
	end
;
tokens(_Source) -> error.

%% A token from a client is hashed as the bytes it sent, which need not be
%% UTF-8; one from the options as its UTF-8 bytes.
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
				{ok, Keys} -> {ok, [{route_key(Prefix), Module} | Keys]};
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
-spec init(map()) -> {ok, #state{}} | {error, term()}.
init(Opts = #{docroot := DocRoot, routes := Routes, limits := #{drain_timeout := Drain}})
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
					ets:insert(?ROUTES, Routes),
					%% Every open connection, so they can be counted and closed.
					?CONNS = ets:new(?CONNS, [named_table, public, set, {write_concurrency, true}]),
					%% Requests and failed logins per client per window, for rate_limit.
					?RATES = ets:new(?RATES, [named_table, public, set, {write_concurrency, true}]),
					start_sweep(Opts),
					self() ! {sweep_uploads, maps:get(upload_dir, Opts), stale_after(Opts)},
					twbs_metrics:init(),
					Certs = cert_files(Opts),
					start_cert_watch(Certs),
					Listeners = [start_listener(Scheme, Port, LSock, Opts) || {Scheme, Port, LSock} <- Sockets],
					_ = [log_listener(Listener, Opts) || Listener <- Listeners],
					logger:notice("twbs serving ~ts", [DocRoot], ?LOG),
					warn_open_auth(Opts),
					{ok, #state{listeners = Listeners, drain_timeout = Drain, certs = Certs}};
				{error, Reason}
				->
					_ = [close_socket(Scheme, LSock) || {Scheme, _Port, LSock} <- Sockets],
					{error, Reason}
			end;
		{error, Reason} -> {error, Reason}
	end
.

handle_call({add_route, Key, Module}, _From, S)
->
	ets:insert(?ROUTES, {Key, Module}),
	{reply, ok, S}
;
handle_call({remove_route, Key}, _From, S)
->
	case ets:member(?ROUTES, Key) of
		true
		->
			ets:delete(?ROUTES, Key),
			{reply, ok, S};
		false -> {reply, {error, no_such_route}, S}
	end
;
handle_call(routes, _From, S)
->
	{reply, lists:sort([{route_path(Key), Module} || {Key, Module} <- ets:tab2list(?ROUTES)]), S}
;
handle_call(reload_certificates, _From, S = #state{certs = []}) -> {reply, {error, no_https}, S};
handle_call(reload_certificates, _From, S = #state{certs = Certs}) -> {reply, reload_certs(Certs), S};
handle_call(_Request, _From, S) -> {reply, {error, unknown_request}, S}.

handle_cast(_Request, S) -> {noreply, S}.

handle_info({'EXIT', Pid, Reason}, S = #state{listeners = Listeners})
->
	case lists:keyfind(Pid, 4, Listeners) of
		false -> {noreply, S};
		{Scheme, Port, _LSock, Pid, _Ctx} when Reason =:= normal
		->
			%% An acceptor only ends normally when its listen socket closed.
			{stop, {listen_socket_closed, Scheme, Port}, S};
		{Scheme, Port, LSock, Pid, Ctx}
		->
			%% Killed, e.g. by a second code reload while it waited in old
			%% code: carry on with a new one on the current code.
			logger:warning("twbs: ~s acceptor on ~p died (~p), restarting", [Scheme, Port, Reason], ?LOG),
			Listener = {Scheme, Port, LSock, start_acceptor(Scheme, LSock, Ctx), Ctx},
			{noreply, S#state{listeners = lists:keyreplace(Pid, 4, Listeners, Listener)}}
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
handle_info({sweep_uploads, Dir, Age}, S)
->
	sweep_uploads(Dir, Age),
	_ = erlang:send_after(?UPLOAD_SWEEP, self(), {sweep_uploads, Dir, Age}),
	{noreply, S}
;
handle_info({sweep, Per}, S)
->
	sweep(Per),
	_ = erlang:send_after(Per * 1000, self(), {sweep, Per}),
	{noreply, S}
;
handle_info(_Message, S) -> {noreply, S}.

%% For stop/0, proc_lib:stop/1, a supervisor's shutdown and a crash alike.
terminate(_Reason, #state{listeners = Listeners, drain_timeout = Drain}) -> shutdown(Listeners, Drain).

code_change(_OldVsn, S, _Extra) -> {ok, S}.

%% Crash reports and sys:get_status/1 show the state without the token
%% hashes.
format_status(Status = #{state := S = #state{listeners = Listeners}})
->
	Status#{state := S#state{listeners = [hide_tokens(Listener) || Listener <- Listeners]}}
;
format_status(Status) -> Status.

hide_tokens({Scheme, Port, LSock, Acceptor, Ctx}) -> {Scheme, Port, LSock, Acceptor, Ctx#{auth := hidden}}.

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

start_listener(Scheme, Port, LSock, Opts)
->
	Ctx = context(Scheme, Opts),
	{Scheme, Port, LSock, start_acceptor(Scheme, LSock, Ctx), Ctx}
.

log_listener({Scheme, Port, LSock, _Acceptor, _Ctx}, Opts)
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
	_ = [logger:warning(Message, [route_path(Key)], ?LOG) || {Key, []} <- Auth],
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

%% packet_size caps every line the HTTP parser will buffer. A longer line
%% makes Erlang's socket driver close the connection on its own, with no
%% chance to answer, so the cap is 4 x max_header_size: twbs counts the
%% bytes itself and answers 414 or 431 for anything between the limit and
%% the cap, while memory per connection stays bounded.
%%
%% On Windows another program may bind a more specific address on a port
%% that is already in use (127.0.0.1:8080 while twbs has 0.0.0.0:8080) and
%% take over that traffic. exclusiveaddruse stops it; other systems don't
%% allow it in the first place.
socket_options(Address, #{limits := #{max_header_size := MaxHeader}})
->
	Family = case tuple_size(Address) of
		4 -> [inet];
		8 -> [inet6, {ipv6_v6only, true}]
	end,
	Exclusive = case os:type() of
		{win32, _} -> [{exclusiveaddruse, true}];
		_ -> []
	end,
	Family ++ [{ip, Address}, {packet_size, 4 * MaxHeader} | ?SOCK_OPTS] ++ Exclusive
.

%% ---------------------------------------------------------------------
%% Logging. twbs's events go to a console handler of its own, one plain
%% line each, instead of the default handler's "=NOTICE REPORT====" blocks;
%% the default handler is told to leave domain [twbs] alone. With
%% access_log set, a file handler collects the [twbs, access] events.
%% ---------------------------------------------------------------------

start_logging(#{access_log := AccessLog})
->
	stop_logging(),
	Console = #{
		config => #{type => standard_io},
		filters => [{twbs, {fun logger_filters:domain/2, {log, sub, [twbs]}}}],
		filter_default => stop,
		formatter => {logger_formatter, #{single_line => true, template => [msg, "\n"]}}},
	ok = logger:add_handler(?CONSOLE_HANDLER, logger_std_h, Console),
	_ = logger:add_handler_filter(default, ?DEFAULT_FILTER, {fun logger_filters:domain/2, {stop, sub, [twbs]}}),
	start_access_log(AccessLog)
.

start_access_log(false) -> ok;
start_access_log(File)
->
	Path = unicode:characters_to_list(File),
	ok = filelib:ensure_dir(Path),
	Handler = #{
		config => #{file => Path, max_no_bytes => 10485760, max_no_files => 5},
		filters => [{access, {fun logger_filters:domain/2, {log, equal, [twbs, access]}}}],
		filter_default => stop,
		formatter => {logger_formatter, #{single_line => true, template => [time, " ", msg, "\n"]}}},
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

%% TLS 1.2 and 1.3 only. ALPN settles on HTTP/1.1, so clients that would
%% rather speak HTTP/2 know not to try it here. log_level hides the notice
%% ssl logs for every client that gives up on a handshake (browsers do it
%% all the time with self-signed certificates); real problems still show.
ssl_options(Tls = #{certfile := CertFile, keyfile := KeyFile})
->
	Fixed = [
		{certfile, CertFile},
		{keyfile, KeyFile},
		{versions, ['tlsv1.3', 'tlsv1.2']},
		{alpn_preferred_protocols, [<<"http/1.1">>]},
		{log_level, warning}],
	Optional = [{Key, Value} || Key <- [cacertfile, password], {ok, Value} <- [maps:find(Key, Tls)]],
	Fixed ++ Optional
.

%% What a connection handler needs to know about the port it came in on.
context(Scheme, Opts)
->
	Keys = [
		docroot, openapi, validate, max_connections, auth, cors, limits, security_headers, hsts,
		trusted_proxies, rate_limit, compress, health, metrics, validate_responses, upload_dir],
	Shared = maps:with(Keys, Opts),
	Shared#{scheme => Scheme, redirect => redirect_port(Scheme, Opts)}
.

redirect_port(http, #{redirect := true, https := #{port := TlsPort}}) -> TlsPort;
redirect_port(_Scheme, _Opts) -> false.

close_listeners(Listeners) -> lists:foreach(fun close_listener/1, Listeners).

close_listener({http, _Port, LSock, _Acceptor, _Ctx}) -> gen_tcp:close(LSock);
close_listener({https, _Port, LSock, _Acceptor, _Ctx}) -> ssl:close(LSock).

%% Stop accepting, let requests in progress finish (up to Drain ms), close
%% every connection and drop the tables. The registered name goes when the
%% process ends, which gen_server:stop/1 waits for.
shutdown(Listeners, Drain)
->
	close_listeners(Listeners),
	%% Busy connections answer with Connection: close, so clients don't
	%% try to send another request on them.
	_ = [Pid ! ?STOPPING || {Pid, busy, _} <- ets:tab2list(?CONNS)],
	drain(deadline(Drain)),
	ets:delete(?CONNS),
	ets:delete(?ROUTES),
	ets:delete(?RATES),
	logger:notice("twbs stopped", [], ?LOG),
	stop_logging()
.

%% Idle connections are closed at once; busy ones get until Deadline to
%% finish the request they are on, then everything left is closed.
drain(Deadline)
->
	_ = [exit(Pid, shutdown) || {Pid, idle, _} <- ets:tab2list(?CONNS)],
	Busy = [Pid || {Pid, busy, _} <- ets:tab2list(?CONNS), is_process_alive(Pid)],
	case Busy =:= [] orelse time_left(Deadline) =:= 0 of
		true
		->
			_ = [exit(Pid, shutdown) || {Pid, _, _} <- ets:tab2list(?CONNS)],
			ok;
		false
		->
			timer:sleep(min(50, time_left(Deadline))),
			drain(Deadline)
	end
.

%% Each connection notes whether it is waiting for a request or busy with one.
mark(State) -> catch ets:update_element(?CONNS, self(), {2, State}).

%% ---------------------------------------------------------------------
%% Acceptors: one per listen socket. Each accepts connections and hands
%% every one to its own handler process.
%% ---------------------------------------------------------------------

start_acceptor(Scheme, LSock, Ctx) -> spawn_link(?MODULE, accept_loop, [Scheme, LSock, Ctx]).

accept_loop(Scheme, LSock, Ctx)
->
	case accept(Scheme, LSock) of
		{ok, Conn}
		->
			_ = hand_off(Conn, Ctx),
			?MODULE:accept_loop(Scheme, LSock, Ctx);
		{error, closed} -> ok;
		{error, Reason}
		->
			logger:error("twbs: accept failed: ~p", [Reason], ?LOG),
			timer:sleep(100),
			?MODULE:accept_loop(Scheme, LSock, Ctx)
	end
.

hand_off(Conn, Ctx = #{max_connections := Max, limits := #{max_client_connections := PerClient}})
->
	Client = connection_client(Conn, maps:get(trusted_proxies, Ctx)),
	case room(Max) andalso client_room(Client, PerClient) of
		true -> start_connection(Conn, Ctx, Client);
		false -> refuse(Conn)
	end
.

%% Who the connection counts against: its address (an IPv6 /64), or
%% nobody for a trusted proxy, whose connections carry many clients.
connection_client(Conn, Proxies)
->
	case peer_ip(peer(Conn)) of
		undefined -> nobody;
		Ip
		->
			case trusted(Ip, Proxies) of
				true -> nobody;
				false -> rate_key(Ip)
			end
	end
.

%% Is there room for one more? A connection killed outright (by a code
%% purge, say) never takes itself off the list, so before saying no, drop
%% the ones that are gone.
room(Max)
->
	case ets:info(?CONNS, size) of
		Count when is_integer(Count), Count < Max -> true;
		Count when is_integer(Count)
		->
			drop_dead(),
			ets:info(?CONNS, size) < Max;
		undefined -> false
	end
.

client_room(nobody, _Max) -> true;
client_room(Client, Max)
->
	case client_count(Client) < Max of
		true -> true;
		false
		->
			drop_dead(),
			client_count(Client) < Max
	end
.

client_count(Client) -> ets:select_count(?CONNS, [{{'_', '_', Client}, [], [true]}]).

drop_dead() -> _ = [ets:delete(?CONNS, Pid) || {Pid, _, _} <- ets:tab2list(?CONNS), not is_process_alive(Pid)], ok.

start_connection(Conn, Ctx, Client)
->
	Pid = spawn(?MODULE, connection, [Conn, Ctx]),
	ets:insert(?CONNS, {Pid, idle, Client}),
	case give(Conn, Pid) of
		ok -> ok;
		error -> ets:delete(?CONNS, Pid)
	end
.

%% Over the limit, a plain HTTP client gets a short 503, sent from a
%% process of its own so the acceptor doesn't wait on it; a TLS client is
%% just closed, since answering would take a whole handshake first.
refuse(Conn = {gen_tcp, _Sock}) -> give(Conn, spawn(?MODULE, refused, [Conn]));
refuse({ssl, Sock}) -> ssl:close(Sock).

refused(Conn = {gen_tcp, Sock})
->
	receive
		{go, Sock} -> ok
	end,
	Response = [
		"HTTP/1.1 503 Service Unavailable\r\n",
		"Date: ", http_date(), "\r\n",
		"Retry-After: 1\r\n",
		"Content-Length: 0\r\n",
		"Connection: close\r\n\r\n"],
	sock_send(Conn, Response),
	linger_close(Conn)
.

%% Make Pid the socket's owner and tell it to start. error if the client
%% has already gone.
give({Transport, Sock}, Pid)
->
	case Transport:controlling_process(Sock, Pid) of
		ok
		->
			Pid ! {go, Sock},
			ok;
		{error, _}
		->
			exit(Pid, kill),
			Transport:close(Sock),
			error
	end
.

%% A connection's own process. It waits until the acceptor has handed it
%% the socket, and takes itself off the list of open connections when done.
connection(Conn = {_Transport, Sock}, Ctx)
->
	receive
		{go, Sock} -> ok
	end,
	try
		start_conn(Conn, Ctx)
	after
		catch ets:delete(?CONNS, self())
	end
.

accept(http, LSock)
->
	case gen_tcp:accept(LSock) of
		{ok, Sock} -> {ok, {gen_tcp, Sock}};
		Error -> Error
	end
;
accept(https, LSock)
->
	case ssl:transport_accept(LSock) of
		{ok, Sock} -> {ok, {ssl, Sock}};
		Error -> Error
	end
.

%% The TLS handshake runs here, in the connection's own process, so a
%% slow or broken client can't hold up the acceptor.
start_conn(Conn = {gen_tcp, _Sock}, Ctx) -> ?MODULE:client_loop(Conn, Ctx);
start_conn({ssl, Sock}, Ctx)
->
	case ssl:handshake(Sock, ?HANDSHAKE_TIMEOUT) of
		{ok, TlsSock} -> ?MODULE:client_loop({ssl, TlsSock}, Ctx);
		{error, _} -> ssl:close(Sock)
	end
.

%% A connection is {gen_tcp, Socket} or {ssl, Socket}. Both modules have
%% the same recv, send and close; options and the peer address go through
%% inet for plain TCP.
sock_recv({Transport, Sock}, Len, Timeout) -> Transport:recv(Sock, Len, Timeout).

sock_send({Transport, Sock}, Data) -> Transport:send(Sock, Data).

sock_close({Transport, Sock}) -> Transport:close(Sock).

sock_shutdown({Transport, Sock}, How) -> Transport:shutdown(Sock, How).

%% Closing while the client is still sending makes the system reset the
%% connection, and the client may lose the response we just sent. So stop
%% writing, read and drop whatever is still coming for a moment, then
%% close (RFC 9112, 9.6).
linger_close(Conn)
->
	_ = sock_shutdown(Conn, write),
	_ = sock_setopts(Conn, [{packet, raw}]),
	drain(Conn, deadline(?LINGER_TIMEOUT)),
	sock_close(Conn)
.

drain(Conn, Deadline)
->
	case sock_recv(Conn, 0, time_left(Deadline)) of
		{ok, _Data} -> drain(Conn, Deadline);
		_ -> ok
	end
.

sock_setopts({gen_tcp, Sock}, Opts) -> inet:setopts(Sock, Opts);
sock_setopts({ssl, Sock}, Opts) -> ssl:setopts(Sock, Opts).

sock_peer({gen_tcp, Sock}) -> inet:peername(Sock);
sock_peer({ssl, Sock}) -> ssl:peername(Sock).

%% ---------------------------------------------------------------------
%% Connection handler
%% ---------------------------------------------------------------------

client_loop(Conn, Ctx = #{scheme := Scheme, cors := Cors, limits := Limits, trusted_proxies := Proxies})
->
	mark(idle),
	case read_request(Conn, Limits) of
		{ok, Req0 = #{method := Method, headers := Headers}, KeepAlive0}
		->
			Started = erlang:monotonic_time(millisecond),
			Req = forwarded(Req0#{scheme => Scheme}, Proxies),
			Response = secure(add_cors(framing(dispatch(Req, Ctx), Req), Headers, Cors), Req, Ctx),
			KeepAlive = KeepAlive0 andalso not draining() andalso not closes(Response),
			Bytes = send_response(Conn, Method, Response, KeepAlive),
			log_access(Req, Response, Bytes, Started),
			observe(Response, Bytes, Started),
			case {KeepAlive, Req} of
				{true, _} -> ?MODULE:client_loop(Conn, Ctx);
				%% An upload that was refused is still coming in.
				{false, #{upload := _}} -> linger_close(Conn);
				{false, _} -> sock_close(Conn)
			end;
		{error, Status, Headers}
		->
			Started = erlang:monotonic_time(millisecond),
			Peer = peer(Conn),
			Req = #{
				scheme => Scheme,
				method => <<"-">>,
				path => undefined,
				headers => Headers,
				peer => Peer,
				client => peer_ip(Peer)},
			Response = secure(add_cors(error_page(Status, error_format(Headers)), Headers, Cors), Req, Ctx),
			Bytes = send_response(Conn, 'GET', Response, false),
			log_access(Req, Response, Bytes, Started),
			observe(Response, Bytes, Started),
			linger_close(Conn);
		{error, _} -> sock_close(Conn)
	end
.

%% The security headers, and HSTS over HTTPS when it is on, added to every
%% response unless the handler set the same header itself.
secure(Response, _Req, #{security_headers := false, hsts := false}) -> Response;
secure({Status, Headers, Body}, #{scheme := Scheme}, #{security_headers := On, hsts := Hsts})
->
	Wanted = security_headers(On) ++ hsts_header(Scheme, Hsts),
	Present = [header_key(Name) || {Name, _} <- Headers],
	{Status, Headers ++ [Header || Header = {Name, _} <- Wanted, not lists:member(header_key(Name), Present)], Body}
.

security_headers(true) -> ?SECURITY_HEADERS;
security_headers(false) -> [].

hsts_header(https, Age) when is_integer(Age) -> [{"Strict-Transport-Security", "max-age=" ++ integer_to_list(Age)}];
hsts_header(_Scheme, _Hsts) -> [].

header_key(Name) -> twbs_text:lower(Name).

%% A streamed body goes chunked to HTTP/1.1 clients; HTTP/1.0 has no
%% chunks, so there it ends when the connection closes.
framing({Status, Headers, {stream, Producer}}, #{version := {1, Minor}}) when Minor >= 1
->
	{Status, Headers, {stream, Producer, chunked}}
;
framing({Status, Headers, {stream, Producer}}, _Req) -> {Status, Headers, {stream, Producer, close}};
%% Handlers see HEAD as GET, but a HEAD can't become a WebSocket.
framing({101, _Headers, {websocket, _Module, _Arg, _Opts}}, #{method := 'HEAD'})
->
	{400, [{"Content-Type", "text/plain"}], <<"Not a WebSocket handshake\n">>}
;
framing(Response, _Req) -> Response.

closes({_Status, _Headers, {stream, _Producer, close}}) -> true;
closes({_Status, _Headers, {websocket, _Module, _Arg, _Opts}}) -> true;
closes(_Response) -> false.

%% Has the server, while stopping, told this connection to finish? The
%% answer is kept, so a producer that asked first doesn't hide it from
%% the connection.
draining()
->
	receive
		?STOPPING
		->
			_ = put(?STOPPING_FLAG, true),
			true
	after 0 -> get(?STOPPING_FLAG) =:= true
	end
.

%% One line per request:
%%   127.0.0.1 http GET /api/users 200 86 1ms "curl/8.18.0"
log_access(Req = #{scheme := Scheme, method := Method, path := Path}, {Status, _, _}, Bytes, Started)
->
	Ms = erlang:monotonic_time(millisecond) - Started,
	Agent = case header(<<"user-agent">>, maps:get(headers, Req, [])) of
		undefined -> "-";
		Value -> Value
	end,
	Args = [client(maps:get(client, Req, undefined)), Scheme, Method, printable(Path), Status, Bytes, Ms, Agent],
	logger:notice("~s ~s ~s ~s ~B ~B ~Bms \"~s\"", Args, ?ACCESS)
.

observe({Status, _, _}, Bytes, Started)
->
	twbs_metrics:observe(Status, Bytes, erlang:monotonic_time(millisecond) - Started)
.

client(undefined) -> "-";
client(Ip) -> inet:ntoa(Ip).

%% ---------------------------------------------------------------------
%% Reverse proxies. Behind a trusted proxy the client is the right-most
%% X-Forwarded-For address that isn't a trusted proxy itself: a client can
%% put anything into the header, but only to the left of what its proxy
%% adds. The scheme comes from X-Forwarded-Proto. Without a trusted proxy
%% in front, both headers are ignored and the client is the peer.
%% ---------------------------------------------------------------------

forwarded(Req = #{peer := Peer, headers := Headers, scheme := Scheme}, Proxies)
->
	PeerIp = peer_ip(Peer),
	case PeerIp =/= undefined andalso trusted(PeerIp, Proxies) of
		false -> Req#{client => PeerIp};
		true
		->
			Chain = [PeerIp | lists:reverse(forwarded_for(header(<<"x-forwarded-for">>, Headers)))],
			Proto = forwarded_proto(header(<<"x-forwarded-proto">>, Headers), Scheme),
			Req#{client => first_untrusted(Chain, Proxies), scheme => Proto}
	end
.

peer_ip({Ip, _Port}) -> Ip;
peer_ip(_Peer) -> undefined.

%% All of the chain trusted: the left-most address is the best there is.
first_untrusted([Ip], _Proxies) -> Ip;
first_untrusted([Ip | Rest], Proxies)
->
	case trusted(Ip, Proxies) of
		true -> first_untrusted(Rest, Proxies);
		false -> Ip
	end
.

forwarded_for(undefined) -> [];
forwarded_for(Value)
->
	[Ip || Part <- binary:split(Value, <<",">>, [global]), {ok, Ip} <- [forwarded_address(twbs_text:trim(Part))]]
.

%% "203.0.113.7", "203.0.113.7:4711", "2001:db8::1" or "[2001:db8::1]:4711".
forwarded_address(<<"[", Rest/binary>>)
->
	[Address | _] = binary:split(Rest, <<"]">>),
	inet:parse_strict_address(binary_to_list(Address))
;
forwarded_address(Text)
->
	case binary:split(Text, <<":">>, [global]) of
		[Host, _Port] -> inet:parse_strict_address(binary_to_list(Host));
		_ -> inet:parse_strict_address(binary_to_list(Text))
	end
.

forwarded_proto(undefined, Scheme) -> Scheme;
forwarded_proto(Value, Scheme)
->
	case twbs_text:lower(twbs_text:trim(hd(binary:split(Value, <<",">>)))) of
		<<"https">> -> https;
		<<"http">> -> http;
		_ -> Scheme
	end
.

trusted(Ip, Proxies) -> [Net || {Net, Prefix} <- Proxies, in_network(Ip, Net, Prefix)] =/= [].

in_network(Ip, Net, Prefix) when tuple_size(Ip) =:= tuple_size(Net)
->
	Shift = address_bits(Ip) - Prefix,
	ip_number(Ip) bsr Shift =:= ip_number(Net) bsr Shift
;
in_network(_Ip, _Net, _Prefix) -> false.

ip_number(Ip)
->
	Width = case tuple_size(Ip) of
		4 -> 8;
		8 -> 16
	end,
	Bits = Width * tuple_size(Ip),
	<<Number:Bits>> = << <<Part:Width>> || Part <- tuple_to_list(Ip) >>,
	Number
.

%% Returns {ok, Req, KeepAlive}; {error, HttpStatus, Headers} for requests
%% we answer with an error page (Headers decide between HTML and JSON); or
%% {error, Reason} when the connection is gone or sat idle too long.
read_request(Conn, Limits = #{idle_timeout := Idle})
->
	case sock_recv(Conn, 0, Idle) of
		{ok, {http_request, Method, Uri, Version}}
		->
			mark(busy),
			read_after_request_line(Conn, {Method, Uri, Version}, Limits);
		{ok, {http_error, _}} -> {error, 400, []};
		{error, emsgsize} -> {error, 414, []};
		{error, Reason} -> {error, Reason}
	end
.

%% A request line over max_header_size gets 414; then the headers, which
%% share that limit with it.
read_after_request_line(Conn, Line = {Method, Uri, _Version}, Limits)
->
	#{max_header_size := Max, header_timeout := Timeout} = Limits,
	case request_line_size(Method, Uri) of
		Size when Size > Max -> {error, 414, []};
		Size
		->
			case read_headers(Conn, [], 0, Size, deadline(Timeout), Limits) of
				{ok, Headers} -> read_rest(Conn, Line, Headers, Limits);
				{error, Status} when is_integer(Status) -> {error, Status, []};
				HeaderError -> HeaderError
			end
	end
.

%% A rough count of the request line's bytes, for max_header_size.
request_line_size(Method, Uri) -> byte_size(term_text(Method)) + uri_size(Uri) + 12.

term_text(Atom) when is_atom(Atom) -> atom_to_binary(Atom);
term_text(Bin) -> Bin.

uri_size({abs_path, Path}) -> byte_size(Path);
uri_size({absoluteURI, _Scheme, Host, _Port, Path}) -> byte_size(Host) + byte_size(Path) + 16;
uri_size({scheme, Scheme, Rest}) -> byte_size(Scheme) + byte_size(Rest);
uri_size(_Uri) -> 1.

%% After the headers: check Host and Expect, then read the body.
read_rest(Conn, {Method, Uri, Version}, Headers, Limits = #{body_timeout := BodyTimeout})
->
	case check_headers(Version, Headers) of
		ok
		->
			case read_body(Conn, Headers, deadline(BodyTimeout), Limits) of
				{ok, Body}
				->
					Req = request(Conn, Method, Uri, Headers, Body),
					{ok, Req#{version => Version}, keep_alive(Version, Headers)};
				%% Read later, and only if the request gets as far as a handler;
				%% the connection closes after it either way.
				{upload, Len}
				->
					Req = request(Conn, Method, Uri, Headers, <<>>),
					{ok, Req#{version => Version, upload => {Conn, Len}}, false};
				{error, Status} when is_integer(Status) -> {error, Status, Headers};
				BodyError -> BodyError
			end;
		{error, Status} -> {error, Status, Headers}
	end
.

request(Conn, Method, Uri, Headers, Body)
->
	{Path, Query} = split_uri(request_path(Uri)),
	#{
		method => method(Method),
		path => Path,
		query => parse_query(Query),
		query_string => Query,
		headers => Headers,
		body => Body,
		peer => peer(Conn)}
.

%% An HTTP/1.1 request needs exactly one Host header, and no request may
%% have two (RFC 9112, 3.2). An Expect other than 100-continue can't be met
%% (RFC 9110, 10.1.1).
check_headers(Version, Headers)
->
	Hosts = length([Value || {<<"host">>, Value} <- Headers]),
	case {Version, Hosts, expect_ok(header(<<"expect">>, Headers))} of
		{{1, 1}, Count, _} when Count =/= 1 -> {error, 400};
		{_, Count, _} when Count > 1 -> {error, 400};
		{_, _, false} -> {error, 417};
		_ -> ok
	end
.

expect_ok(undefined) -> true;
expect_ok(Expect) -> twbs_text:lower(twbs_text:trim(Expect)) =:= <<"100-continue">>.

%% Deadlines are absolute, so a client can't stretch a request by sending
%% it a byte at a time: every read gets only the time that is left.
deadline(Ms) -> erlang:monotonic_time(millisecond) + Ms.

time_left(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

%% The parser only makes atoms of OPTIONS, GET, HEAD, POST, PUT, DELETE and
%% TRACE; anything else arrives as a binary. Turn PATCH into an atom too so
%% handlers can match all the REST methods the same way. Other methods stay
%% binaries: making atoms from client input would fill the atom table.
method(<<"PATCH">>) -> 'PATCH';
method(Method) -> Method.

%% Too many headers, or more bytes than max_header_size in all, get 431.
read_headers(_Conn, _Acc, Count, _Bytes, _Deadline, #{max_headers := Max}) when Count >= Max -> {error, 431};
read_headers(_Conn, _Acc, _Count, Bytes, _Deadline, #{max_header_size := Max}) when Bytes > Max -> {error, 431};
read_headers(Conn, Acc, Count, Bytes, Deadline, Limits)
->
	case sock_recv(Conn, 0, time_left(Deadline)) of
		{ok, {http_header, _, Name0, _, Value}}
		->
			Name = header_name(Name0),
			Size = byte_size(Name) + byte_size(Value) + 4,
			read_headers(Conn, [{Name, Value} | Acc], Count + 1, Bytes + Size, Deadline, Limits);
		{ok, http_eoh} -> {ok, Acc};
		{ok, {http_error, _}} -> {error, 400};
		{error, timeout} -> {error, 408};
		{error, emsgsize} -> {error, 431};
		{error, Reason} -> {error, Reason}
	end
.

%% Known headers arrive as atoms ('Content-Length'), others as binaries.
%% Make them all lower-case binaries so handlers have one form to match.
header_name(Name) when is_atom(Name) -> twbs_text:lower(atom_to_binary(Name));
header_name(Name) -> twbs_text:lower(Name).

header(Name, Headers)
->
	case lists:keyfind(Name, 1, Headers) of
		{_, Value} -> Value;
		false -> undefined
	end
.

%% The http_bin parser stops after the headers. For a body, switch the
%% socket to raw (and line mode for chunk sizes), read the body, then
%% switch back so the next request on this connection is parsed again.
read_body(Conn, Headers, Deadline, #{max_body := MaxBody, max_upload := MaxUpload})
->
	case {header(<<"transfer-encoding">>, Headers), header(<<"content-length">>, Headers)} of
		{undefined, undefined} -> {ok, <<>>};
		{undefined, LenBin}
		->
			case content_length(LenBin) of
				{ok, 0} -> {ok, <<>>};
				{ok, Len} when Len =< MaxBody -> recv_body(Conn, Headers, {length, Len}, Deadline);
				{ok, Len} when Len =< MaxUpload -> {upload, Len};
				{ok, _} -> {error, 413};
				error -> {error, 400}
			end;
		{Encoding, undefined}
		->
			case twbs_text:lower(twbs_text:trim(Encoding)) of
				<<"chunked">> -> recv_body(Conn, Headers, {chunked, MaxBody}, Deadline);
				_ -> {error, 501}
			end;
		_
		->
			%% Both at once is how request smuggling starts: refuse it.
			{error, 400}
	end
.

content_length(Bin)
->
	try binary_to_integer(twbs_text:trim(Bin)) of
		Len when Len >= 0 -> {ok, Len};
		_ -> error
	catch
		error:badarg -> error
	end
.

%% How is {length, Len} for a Content-Length body or {chunked, MaxBody}.
recv_body(Conn, Headers, How, Deadline)
->
	send_continue(Conn, Headers),
	Result = read_body_as(How, Conn, Deadline),
	_ = sock_setopts(Conn, [{packet, http_bin}]),
	case Result of
		{error, timeout} -> {error, 408};
		_ -> Result
	end
.

read_body_as({length, Len}, Conn, Deadline) -> read_exact(Conn, Len, Deadline);
read_body_as({chunked, MaxBody}, Conn, Deadline) -> read_chunks(Conn, [], 0, Deadline, MaxBody).

%% Clients such as curl wait for this before sending a larger body.
send_continue(Conn, Headers)
->
	case header(<<"expect">>, Headers) of
		undefined -> ok;
		Expect
		->
			case twbs_text:lower(Expect) of
				<<"100-continue">> -> sock_send(Conn, <<"HTTP/1.1 100 Continue\r\n\r\n">>);
				_ -> ok
			end
	end
.

read_exact(Conn, Len, Deadline)
->
	_ = sock_setopts(Conn, [{packet, raw}]),
	sock_recv(Conn, Len, time_left(Deadline))
.

read_line(Conn, Deadline)
->
	_ = sock_setopts(Conn, [{packet, line}]),
	sock_recv(Conn, 0, time_left(Deadline))
.

%% A chunked body is "<hex size>[;extension]\r\n<data>\r\n" repeated,
%% ending with a chunk of size 0 and optional trailer lines.
read_chunks(Conn, Acc, Total, Deadline, MaxBody)
->
	case read_line(Conn, Deadline) of
		{ok, Line}
		->
			case chunk_size(Line) of
				{ok, 0} -> skip_trailers(Conn, iolist_to_binary(Acc), 0, Deadline);
				{ok, Len} when Total + Len =< MaxBody
				->
					case read_exact(Conn, Len + 2, Deadline) of
						{ok, <<Data:Len/binary, "\r\n">>}
						->
							read_chunks(Conn, [Acc, Data], Total + Len, Deadline, MaxBody);
						{ok, _} -> {error, 400};
						DataError -> DataError
					end;
				{ok, _} -> {error, 413};
				error -> {error, 400}
			end;
		LineError -> LineError
	end
.

chunk_size(Line)
->
	[Hex | _] = binary:split(Line, [<<";">>, <<"\r">>, <<"\n">>]),
	try binary_to_integer(twbs_text:trim(Hex), 16) of
		Len when Len >= 0 -> {ok, Len};
		_ -> error
	catch
		error:badarg -> error
	end
.

skip_trailers(_Conn, _Body, Count, _Deadline) when Count >= 100 -> {error, 400};
skip_trailers(Conn, Body, Count, Deadline)
->
	case read_line(Conn, Deadline) of
		{ok, <<"\r\n">>} -> {ok, Body};
		{ok, <<"\n">>} -> {ok, Body};
		{ok, _Trailer} -> skip_trailers(Conn, Body, Count + 1, Deadline);
		Error -> Error
	end
.

request_path({abs_path, Path}) -> Path;
request_path({absoluteURI, _, _, _, Path}) -> Path;
request_path(_) -> undefined.

%% <<"/a/b?x=1#top">> -> {<<"/a/b">>, <<"x=1">>}
split_uri(undefined) -> {undefined, <<>>};
split_uri(Uri)
->
	[NoFragment | _] = binary:split(Uri, <<"#">>),
	case binary:split(NoFragment, <<"?">>) of
		[Path, Query] -> {Path, Query};
		[Path] -> {Path, <<>>}
	end
.

parse_query(<<>>) -> [];
parse_query(Query)
->
	case uri_string:dissect_query(Query) of
		Pairs when is_list(Pairs) -> Pairs;
		_ -> []
	end
.

peer(Conn)
->
	case sock_peer(Conn) of
		{ok, Peer} -> Peer;
		_ -> undefined
	end
.

printable(undefined) -> "-";
printable(Path) -> Path.

%% Connection is a list of tokens, maybe spread over several headers.
keep_alive(Version, Headers)
->
	Values = [Value || {<<"connection">>, Value} <- Headers],
	Split = [Token || Value <- Values, Token <- binary:split(Value, <<",">>, [global])],
	Tokens = [twbs_text:lower(twbs_text:trim(Token)) || Token <- Split],
	Close = lists:member(<<"close">>, Tokens),
	case Version of
		{1, 1} -> not Close;
		_ -> lists:member(<<"keep-alive">>, Tokens) andalso not Close
	end
.

%% ---------------------------------------------------------------------
%% Routing: handler modules first, then static files
%% ---------------------------------------------------------------------

%% Only plain HTTP is redirected: behind a proxy that says the request came
%% in over HTTPS, redirecting would loop forever.
dispatch(Req = #{scheme := http}, #{redirect := TlsPort}) when is_integer(TlsPort) -> redirect_to_https(Req, TlsPort);
dispatch(#{path := undefined, headers := Headers}, _Ctx) -> error_page(400, error_format(Headers));
dispatch(Req = #{path := Path, headers := Headers}, Ctx)
->
	Fmt = error_format(Headers),
	case decode_path(Path) of
		{ok, Segments} -> dispatch_path(Req, Segments, Ctx, Fmt);
		error -> error_page(400, Fmt)
	end
.

%% In order: /healthz (never rate limited), the rate limit, CORS preflight,
%% /openapi.json and /docs, auth, then /metrics, routes and static files.
dispatch_path(Req = #{method := Method}, Segments, Ctx = #{rate_limit := Rate}, Fmt)
->
	case builtin(Segments, Ctx) of
		{ok, health} -> serve_builtin(Method, health, Ctx, Fmt);
		Builtin
		->
			case rate_check(maps:get(client, Req, undefined), Rate) of
				ok -> dispatch_allowed(Req, Segments, Builtin, Ctx, Fmt);
				{limited, Wait} -> too_many_requests(Wait, Fmt)
			end
	end
.

dispatch_allowed(Req = #{method := Method, headers := Headers}, Segments, Builtin, Ctx = #{cors := Cors}, Fmt)
->
	case {is_preflight(Req, Cors), Builtin} of
		{true, _} -> preflight_response(Headers, Cors);
		{false, {ok, Page}} when Page =:= spec; Page =:= docs -> serve_builtin(Method, Page, Ctx, Fmt);
		{false, _}
		->
			case check_auth(Req, Segments, Ctx, Fmt) of
				ok when Builtin =:= {ok, metrics} -> serve_builtin(Method, metrics, Ctx, Fmt);
				ok -> route_or_static(Req, Segments, Ctx, Fmt);
				Refused -> Refused
			end
	end
.

route_or_static(Req = #{method := Method, headers := Headers}, Segments, Ctx, Fmt)
->
	#{docroot := DocRoot, limits := Limits, compress := Compress} = Ctx,
	case find_route(Segments) of
		{ok, Module, PathInfo}
		->
			case receive_upload(Req, Limits, maps:get(upload_dir, Ctx)) of
				{ok, Received}
				->
					HandlerReq = Received#{method := handler_method(Method), path_info => PathInfo},
					Response = run_handler(Module, HandlerReq, Fmt, Ctx),
					remove_upload(Received),
					compress(Response, Headers, Compress);
				{error, Status} -> error_page(Status, Fmt)
			end;
		none when is_map_key(upload, Req) -> error_page(413, Fmt);
		none -> serve_static(Req, Segments, DocRoot, Fmt)
	end
.

%% ---------------------------------------------------------------------
%% Uploads: a body over max_body (up to max_upload) is written to a temp
%% file once the request has reached a handler, which gets its name as
%% body_file. The file, and any part files twbs_multipart made next to
%% it, are deleted after the handler answers.
%% ---------------------------------------------------------------------

receive_upload(Req = #{upload := {Conn, Len}, headers := Headers}, #{body_timeout := Timeout}, Dir)
->
	File = upload_file(Dir),
	case file:open(File, [write, raw, binary]) of
		{ok, Fd}
		->
			_ = send_continue(Conn, Headers),
			_ = sock_setopts(Conn, [{packet, raw}]),
			Result = spool(Conn, Fd, Len, deadline(Timeout)),
			_ = file:close(Fd),
			case Result of
				ok -> {ok, maps:remove(upload, Req#{body_file => File})};
				{error, Status}
				->
					_ = file:delete(File),
					{error, Status}
			end;
		{error, Reason}
		->
			logger:error("twbs: can't write upload file ~ts: ~p", [File, Reason], ?LOG),
			{error, 500}
	end
;
receive_upload(Req, _Limits, _Dir) -> {ok, Req}.

%% Exactly Left bytes, so nothing after the body ends up in the file.
spool(_Conn, _Fd, 0, _Deadline) -> ok;
spool(Conn, Fd, Left, Deadline)
->
	case sock_recv(Conn, min(Left, ?FILE_CHUNK), time_left(Deadline)) of
		{ok, Data}
		->
			case file:write(Fd, Data) of
				ok -> spool(Conn, Fd, Left - byte_size(Data), Deadline);
				{error, _} -> {error, 500}
			end;
		{error, timeout} -> {error, 408};
		{error, _} -> {error, 400}
	end
.

upload_file(Dir)
->
	Name = io_lib:format("upload_~B_~B", [os:system_time(microsecond), erlang:unique_integer([positive])]),
	File = filename:join(Dir, lists:flatten(Name)),
	_ = filelib:ensure_dir(File),
	File
.

default_upload_dir() -> filename:join(os:getenv("TEMP", os:getenv("TMPDIR", "/tmp")), "twbs_uploads").

%% A file in use is written to, or handed to a handler, within body_timeout
%% plus handler_timeout; older ones were left by a VM that went down in
%% the middle of an upload. At least an hour, as another twbs on the same
%% folder may have longer limits.
stale_after(#{limits := #{body_timeout := Body, handler_timeout := Handler}}) -> max(?STALE_UPLOAD, Body + Handler).

%% Only upload_* files (part files included) are touched, so an upload_dir
%% shared with other files is safe.
sweep_uploads(Dir, Age)
->
	Oldest = erlang:system_time(second) - Age div 1000,
	Files = filelib:wildcard(filename:join(Dir, "upload_*")),
	Stale = [File || File <- Files, modified(File) < Oldest],
	_ = [file:delete(File) || File <- Stale],
	case Stale of
		[] -> ok;
		_ -> logger:notice("twbs: removed ~B forgotten upload files from ~ts", [length(Stale), Dir], ?LOG)
	end
.

modified(File)
->
	case file:read_file_info(File, [{time, posix}]) of
		{ok, #file_info{mtime = MTime}} -> MTime;
		{error, _} -> infinity
	end
.

remove_upload(#{body_file := File})
->
	_ = [file:delete(Path) || Path <- [File | filelib:wildcard(File ++ ".part*")]],
	ok
;
remove_upload(_Req) -> ok.

%% ---------------------------------------------------------------------
%% Auth: bearer tokens for the paths under an auth prefix
%% ---------------------------------------------------------------------

%% ok, or the answer for a request that may not go on: 401 without one of
%% the tokens, 429 (even with a good token) for a client that has already
%% failed auth_failures times in this rate window.
check_auth(Req = #{headers := Headers}, Segments, #{auth := Auth, rate_limit := Rate}, Fmt)
->
	case authorized(Segments, Headers, Auth) of
		open -> ok;
		Result
		->
			Client = maps:get(client, Req, undefined),
			case {auth_blocked(Client, Rate), Result} of
				{{limited, Wait}, _} -> too_many_requests(Wait, Fmt);
				{ok, granted} -> ok;
				{ok, denied}
				->
					count_auth_failure(Client, Rate),
					unauthorized(Fmt)
			end
	end
.

%% open when no auth prefix covers the path; otherwise granted or denied by
%% the tokens of the longest prefix that does.
authorized(_Segments, _Headers, []) -> open;
authorized(Segments, Headers, Auth)
->
	case lists:keysort(1, [{length(Prefix), Hashes} || {Prefix, Hashes} <- Auth, lists:prefix(Prefix, Segments)]) of
		[] -> open;
		Matches
		->
			{_, Hashes} = lists:last(Matches),
			case bearer_token(header(<<"authorization">>, Headers)) of
				undefined -> denied;
				Token -> granted(lists:member(token_hash(Token), Hashes))
			end
	end
.

granted(true) -> granted;
granted(false) -> denied.

%% "Bearer abc" -> <<"abc">>; the word Bearer in any case.
bearer_token(Value) when is_binary(Value), byte_size(Value) > 7
->
	<<Scheme:7/binary, Token/binary>> = Value,
	case twbs_text:lower(Scheme) of
		<<"bearer ">> -> twbs_text:trim(Token);
		_ -> undefined
	end
;
bearer_token(_Value) -> undefined.

unauthorized(Fmt)
->
	{401, Headers, Body} = error_page(401, Fmt),
	{401, [{"WWW-Authenticate", "Bearer realm=\"twbs\""} | Headers], Body}
.

%% ---------------------------------------------------------------------
%% Rate limits: a counter per client per window of per seconds in ?RATES,
%% keyed {Kind, Ip, Window}. Windows that have ended are swept every per
%% seconds by the server.
%% ---------------------------------------------------------------------

%% ok, or {limited, Seconds} once the client has made more than requests
%% requests in this window (Seconds until the window ends).
rate_check(_Client, false) -> ok;
rate_check(undefined, _Rate) -> ok;
rate_check(Client, #{requests := Max, per := Per})
->
	{Window, Wait} = rate_window(Per),
	Key = {requests, rate_key(Client), Window},
	case catch ets:update_counter(?RATES, Key, 1, {Key, 0}) of
		Count when is_integer(Count), Count > Max -> {limited, Wait};
		_ -> ok
	end
.

auth_blocked(_Client, false) -> ok;
auth_blocked(undefined, _Rate) -> ok;
auth_blocked(Client, #{auth_failures := Max, per := Per})
->
	{Window, Wait} = rate_window(Per),
	case catch ets:lookup(?RATES, {auth, rate_key(Client), Window}) of
		[{_, Count}] when Count >= Max -> {limited, Wait};
		_ -> ok
	end
.

count_auth_failure(_Client, false) -> ok;
count_auth_failure(undefined, _Rate) -> ok;
count_auth_failure(Client, #{per := Per})
->
	{Window, _Wait} = rate_window(Per),
	Key = {auth, rate_key(Client), Window},
	_ = (catch ets:update_counter(?RATES, Key, 1, {Key, 0})),
	ok
.

%% Who a counter is for. An IPv6 client usually has a whole /64 to pick
%% addresses from, so the /64 is counted; an IPv4 address mapped into IPv6
%% (::ffff:a.b.c.d) counts as that IPv4 address.
rate_key({0, 0, 0, 0, 0, 16#ffff, High, Low}) -> {High bsr 8, High band 255, Low bsr 8, Low band 255};
rate_key({A, B, C, D, _, _, _, _}) -> {A, B, C, D, 0, 0, 0, 0};
rate_key(Ipv4) -> Ipv4.

%% {the window this second is in, seconds until it ends}
rate_window(Per)
->
	Now = erlang:system_time(second),
	{Now div Per, Per - Now rem Per}
.

too_many_requests(Wait, Fmt)
->
	twbs_metrics:count(rate_limited),
	{429, Headers, Body} = error_page(429, Fmt),
	{429, [{"Retry-After", integer_to_list(Wait)} | Headers], Body}
.

start_sweep(#{rate_limit := #{per := Per}}) -> _ = erlang:send_after(Per * 1000, self(), {sweep, Per}), ok;
start_sweep(_Opts) -> ok.

%% Drops the counters of every window before the current one.
sweep(Per)
->
	{Current, _Wait} = rate_window(Per),
	_ = ets:select_delete(?RATES, [{{{'_', '_', '$1'}, '_'}, [{'<', '$1', Current}], [true]}]),
	ok
.

%% ---------------------------------------------------------------------
%% CORS: twbs answers preflight requests itself, and client_loop adds the
%% Access-Control headers to every response for an allowed Origin.
%% ---------------------------------------------------------------------

is_preflight(_Req, false) -> false;
is_preflight(#{method := 'OPTIONS', headers := Headers}, Cors)
->
	header(<<"access-control-request-method">>, Headers) =/= undefined
		andalso allowed_origin(header(<<"origin">>, Headers), Cors) =/= none
;
is_preflight(_Req, _Cors) -> false.

preflight_response(Headers, #{max_age := MaxAge})
->
	Allow = [
		{"Access-Control-Allow-Methods", "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"},
		{"Access-Control-Allow-Headers", allowed_headers(header(<<"access-control-request-headers">>, Headers))},
		{"Access-Control-Max-Age", integer_to_list(MaxAge)}],
	{204, Allow, <<>>}
.

%% The header names the page asked for, keeping only the characters a
%% header name can have.
allowed_headers(undefined) -> "Authorization, Content-Type";
allowed_headers(Requested) -> << <<C>> || <<C>> <= Requested, header_name_char(C) >>.

header_name_char(C) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9 -> true;
header_name_char(C) -> lists:member(C, "-, ").

%% none, or the Access-Control-Allow-Origin value for this Origin.
allowed_origin(undefined, _Cors) -> none;
allowed_origin(_Origin, #{origins := any}) -> <<"*">>;
allowed_origin(Origin, #{origins := Origins})
->
	case lists:member(twbs_text:lower(Origin), Origins) of
		true -> Origin;
		false -> none
	end
.

add_cors(Response, _Headers, false) -> Response;
add_cors(Response = {Status, RespHeaders, Body}, Headers, Cors)
->
	case allowed_origin(header(<<"origin">>, Headers), Cors) of
		none -> Response;
		Origin -> {Status, cors_headers(Origin) ++ RespHeaders, Body}
	end
.

cors_headers(<<"*">>) -> [{"Access-Control-Allow-Origin", "*"}, {"Access-Control-Expose-Headers", ?CORS_EXPOSE}];
cors_headers(Origin)
->
	[{"Access-Control-Allow-Origin", Origin}, {"Vary", "Origin"}, {"Access-Control-Expose-Headers", ?CORS_EXPOSE}]
.

%% ---------------------------------------------------------------------
%% OpenAPI: /openapi.json and /docs come before routes and static files
%% ---------------------------------------------------------------------

%% These come before routes, so a handler routed at one of them is never
%% reached while it is on.
builtin([<<"healthz">>], #{health := true}) -> {ok, health};
builtin([<<"metrics">>], #{metrics := true}) -> {ok, metrics};
builtin([<<"openapi.json">>], #{openapi := Info}) when Info =/= false -> {ok, spec};
builtin([<<"docs">>], #{openapi := Info}) when Info =/= false -> {ok, docs};
builtin(_Segments, _Ctx) -> none.

serve_builtin(Method, Page, Ctx, _Fmt) when Method =:= 'GET'; Method =:= 'HEAD' -> builtin_page(Page, Ctx);
serve_builtin(_Method, _Page, _Ctx, Fmt) -> method_not_allowed(Fmt).

builtin_page(health, _Ctx) -> {200, [{"Content-Type", "text/plain"}, {"Cache-Control", "no-store"}], <<"ok\n">>};
builtin_page(metrics, _Ctx)
->
	Open = case ets:info(?CONNS, size) of
		Size when is_integer(Size) -> Size;
		undefined -> 0
	end,
	Type = "text/plain; version=0.0.4; charset=utf-8",
	{200, [{"Content-Type", Type}, {"Cache-Control", "no-store"}], iolist_to_binary(twbs_metrics:render(Open))}
;
builtin_page(spec, #{openapi := Info, auth := Auth})
->
	{200, [{"Content-Type", "application/json"}], iolist_to_binary(json:encode(openapi_spec(Info, Auth)))}
;
builtin_page(docs, #{openapi := Info}) -> {200, [{"Content-Type", "text/html; charset=utf-8"}], docs_page(Info)}.

%% Built from the routes on every request, so it always matches what is
%% routed right now. Paths under an auth prefix are marked as needing a
%% bearer token, which gives Swagger UI its Authorize button.
openapi_spec(Info, Auth)
->
	Routes = lists:sort(route_list()),
	Parts = [Part || {Key, Module} <- Routes, {ok, Part} <- [handler_openapi(Key, Module)]],
	{Paths, Components} = lists:foldl(fun merge_part/2, {#{}, #{}}, Parts),
	Spec = #{openapi => <<"3.1.0">>, info => Info, paths => secure_paths(Paths, Auth), components => Components},
	case Auth of
		[] -> Spec;
		_ -> Spec#{components := merge_components(Components, #{securitySchemes => ?BEARER_SCHEME})}
	end
.

secure_paths(Paths, []) -> Paths;
secure_paths(Paths, Auth)
->
	maps:from_list([{Path, secure_item(Path, Item, Auth)} || {Path, Item} <- maps:to_list(Paths)])
.

secure_item(Path, Item, Auth) when is_map(Item)
->
	case authorized(segments(Path), [], Auth) of
		open -> Item;
		_Protected -> maps:from_list([secure_operation(Key, Value) || {Key, Value} <- maps:to_list(Item)])
	end
;
secure_item(_Path, Item, _Auth) -> Item.

secure_operation(Key, Operation) when is_map(Operation)
->
	case lists:member(string:lowercase(unicode:characters_to_binary(atom_or_text(Key))), ?HTTP_METHODS) of
		true -> {Key, Operation#{security => [#{bearerAuth => []}]}};
		false -> {Key, Operation}
	end
;
secure_operation(Key, Value) -> {Key, Value}.

atom_or_text(Key) when is_atom(Key) -> atom_to_binary(Key);
atom_or_text(Key) -> Key.

segments(Path) -> [Seg || Seg <- binary:split(Path, <<"/">>, [global]), Seg =/= <<>>].

merge_part({Paths, Components}, {AllPaths, AllComponents})
->
	{maps:merge(AllPaths, Paths), merge_components(AllComponents, Components)}
.

%% A handler without openapi/0 is left out; one whose openapi/0 crashes is
%% left out and logged, so a mistake there can't break the whole spec.
handler_openapi(Key, Module)
->
	case erlang:function_exported(Module, openapi, 0) of
		false -> none;
		true
		->
			try
				{ok, prefix_paths(route_path(Key), Module:openapi())}
			catch
				Class:Reason
				->
					logger:error("twbs: ~p:openapi/0 failed: ~p:~p", [Module, Class, Reason], ?LOG),
					none
			end
	end
.

prefix_paths(Prefix, Doc) when is_map(Doc)
->
	Relative = maps:to_list(maps:get(paths, Doc, #{})),
	Paths = maps:from_list([{full_path(Prefix, Path), Item} || {Path, Item} <- Relative]),
	{Paths, maps:get(components, Doc, #{})}
;
prefix_paths(_Prefix, Doc) -> error({bad_openapi, Doc}).

%% "/api/users" + "/" -> "/api/users", "/api/users" + "/{id}" -> "/api/users/{id}"
full_path(Prefix, Path)
->
	case {Prefix, unicode:characters_to_binary(Path)} of
		{<<"/">>, Relative} -> Relative;
		{_, <<"/">>} -> Prefix;
		{_, Relative = <<"/", _/binary>>} -> <<Prefix/binary, Relative/binary>>;
		{_, Relative} -> <<Prefix/binary, "/", Relative/binary>>
	end
.

%% components is a map of maps (schemas, responses, ...): merge each kind.
merge_components(A, B) -> maps:merge_with(fun merge_kind/3, A, B).

merge_kind(_Kind, A, B) -> maps:merge(A, B).

docs_page(#{title := Title})
->
	iolist_to_binary([
		"<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n",
		"<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n",
		"<title>", html_escape(Title), "</title>\n",
		"<link rel=\"stylesheet\" href=\"", ?SWAGGER_UI, "/swagger-ui.css\"",
		" integrity=\"", ?SWAGGER_CSS_HASH, "\" crossorigin=\"anonymous\">\n",
		"</head>\n<body>\n<div id=\"ui\"></div>\n",
		"<script src=\"", ?SWAGGER_UI, "/swagger-ui-bundle.js\"",
		" integrity=\"", ?SWAGGER_JS_HASH, "\" crossorigin=\"anonymous\"></script>\n",
		"<script>SwaggerUIBundle({url: \"/openapi.json\", dom_id: \"#ui\"});</script>\n",
		"</body>\n</html>\n"])
.

html_escape(Bin) -> << <<(html_char(C))/binary>> || <<C>> <= Bin >>.

html_char($<) -> <<"&lt;">>;
html_char($>) -> <<"&gt;">>;
html_char($&) -> <<"&amp;">>;
html_char($") -> <<"&quot;">>;
html_char(C) -> <<C>>.

%% With redirect on, plain HTTP only sends clients over to HTTPS: 301 for
%% GET and HEAD, 308 for other methods so they keep their method and body.
redirect_to_https(#{method := Method, path := Path, query_string := Query, headers := Headers}, TlsPort)
->
	Port = case TlsPort of
		443 -> "";
		_ -> [":", integer_to_list(TlsPort)]
	end,
	Target = case Path of
		undefined -> "/";
		_ -> Path
	end,
	QueryPart = case Query of
		<<>> -> "";
		_ -> ["?", Query]
	end,
	Status = case Method of
		'GET' -> 301;
		'HEAD' -> 301;
		_ -> 308
	end,
	Location = ["https://", host_name(header(<<"host">>, Headers)), Port, Target, QueryPart],
	{Status, [{"Location", Location}], <<>>}
.

%% The Host header without its port, or localhost if it is missing or has
%% characters that don't belong in a host name. An IPv6 address keeps its
%% brackets: "[::1]:8080" -> "[::1]", "example.com:8080" -> "example.com".
host_name(undefined) -> "localhost";
host_name(Host)
->
	Name = case binary:split(Host, <<"]">>) of
		[V6, _] -> <<V6/binary, "]">>;
		[_] -> hd(binary:split(Host, <<":">>))
	end,
	case Name =/= <<>> andalso lists:all(fun host_char/1, binary_to_list(Name)) of
		true -> Name;
		false -> "localhost"
	end
.

host_char(C) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9 -> true;
host_char(C) -> lists:member(C, "-.[]:").

%% Split before decoding, so an encoded slash (%2F) stays inside its segment.
decode_path(Path)
->
	Segments = [decode_segment(Seg) || Seg <- binary:split(Path, <<"/">>, [global]), Seg =/= <<>>],
	case lists:all(fun is_binary/1, Segments) of
		true -> {ok, Segments};
		false -> error
	end
.

%% percent_decode/1 returns an error for a bad escape, but throws for raw
%% bytes that aren't UTF-8.
decode_segment(Segment)
->
	try
		uri_string:percent_decode(Segment)
	catch
		throw:_ -> error
	end
.

find_route(Segments)
->
	Routes = [{Prefix, Module} || {Prefix, Module} <- route_list(), lists:prefix(Prefix, Segments)],
	Matches = [route_match(Prefix, Module, Segments) || {Prefix, Module} <- Routes],
	case lists:reverse(lists:keysort(1, Matches)) of
		[{_, Module, PathInfo} | _] -> {ok, Module, PathInfo};
		[] -> none
	end
.

route_match(Prefix, Module, Segments) -> {length(Prefix), Module, lists:nthtail(length(Prefix), Segments)}.

%% The routes, or none while the server isn't running.
route_list()
->
	try ets:tab2list(?ROUTES) of
		Routes -> Routes
	catch
		error:badarg -> []
	end
.

%% Handlers answer HEAD as if it were GET; send_response leaves out the body.
handler_method('HEAD') -> 'GET';
handler_method(Method) -> Method.

%% Validation runs inside the try too: if the handler's openapi/0 crashes,
%% the client gets a 500 and the shell shows why.
run_handler(Module, Req, Fmt, Ctx)
->
	#{validate := Validate, validate_responses := Check, limits := #{handler_timeout := Timeout}} = Ctx,
	try validate_request(Validate, Module, Req) of
		{ok, Extra} -> call_handler(Module, maps:merge(Req, Extra), Fmt, Timeout, Check);
		{reject, Response} -> Response
	catch
		Class:Reason:Stack -> handler_failed(Module, Class, Reason, Stack, Fmt)
	end
.

%% The handler runs in a worker process linked to the connection, so one
%% that hangs can be stopped after handler_timeout (504), and closing the
%% connection takes its worker with it.
call_handler(Module, Req, Fmt, Timeout, Check)
->
	Ref = make_ref(),
	Worker = spawn_link(?MODULE, handler_worker, [self(), Ref, Module, Req, Check]),
	receive
		{Ref, {ok, Response}} -> Response;
		{Ref, {failed, Class, Reason, Stack}} -> handler_failed(Module, Class, Reason, Stack, Fmt)
	after Timeout
		->
			%% Unlinked first, so killing the worker doesn't kill the connection.
			unlink(Worker),
			exit(Worker, kill),
			receive
				{Ref, _Late} -> ok
			after 0 -> ok
			end,
			logger:warning("twbs: ~p:handle/1 took longer than ~B ms, answered 504", [Module, Timeout], ?LOG),
			twbs_metrics:count(handler_timeout),
			error_page(504, Fmt)
	end
.

%% With Check (the validate_responses option) the handler's answer is
%% compared with its description here, in the worker, so the time it takes
%% counts towards handler_timeout.
-spec handler_worker(pid(), reference(), module(), request(), boolean()) -> term().
handler_worker(Connection, Ref, Module, Req, Check)
->
	Result = try check_response(Module:handle(Req)) of
		Response -> {ok, Response}
	catch
		Class:Reason:Stack -> {failed, Class, Reason, Stack}
	end,
	case {Check, Result} of
		{true, {ok, Checked}} -> validate_response(Module, Req, Checked);
		_ -> ok
	end,
	Connection ! {Ref, Result}
.

%% Only logs: the answer goes to the client either way.
validate_response(Module, Req = #{method := Method, path := Path}, Response = {Status, _, _})
->
	case response_problems(Module, Req, Response) of
		ok -> ok;
		{mismatch, Problems}
		->
			Format = "twbs: ~p answered ~s ~ts with ~B, which its OpenAPI description doesn't allow: ~p",
			logger:warning(Format, [Module, Method, Path, Status, Problems], ?LOG);
		{failed, Class, Reason}
		->
			logger:error("twbs: checking the answer of ~p failed: ~p:~p", [Module, Class, Reason], ?LOG)
	end
.

response_problems(Module, Req, Response)
->
	case erlang:function_exported(Module, openapi, 0) of
		true
		->
			try
				twbs_validate:response(Module, Req, Response)
			catch
				Class:Reason -> {failed, Class, Reason}
			end;
		false -> ok
	end
.

handler_failed(Module, Class, Reason, Stack, Fmt)
->
	logger:error("twbs: request to ~p failed: ~p:~p ~p", [Module, Class, Reason, Stack], ?LOG),
	error_page(500, Fmt)
.

validate_request(true, Module, Req)
->
	case erlang:function_exported(Module, openapi, 0) of
		true -> twbs_validate:request(Module, Req);
		false -> {ok, #{}}
	end
;
validate_request(false, _Module, _Req) -> {ok, #{}}.

check_response(Response = {101, Headers, {websocket, Module, _Arg, Opts}})
	when is_list(Headers), is_atom(Module), is_map(Opts)
->
	Response
;
check_response(Response = {Status, Headers, {stream, Producer}})
	when is_integer(Status), Status >= 200, Status =< 599, is_list(Headers), is_function(Producer, 1)
->
	Response
;
check_response({Status, Headers, Body}) when is_integer(Status), Status >= 200, Status =< 599, is_list(Headers)
->
	{Status, Headers, iolist_to_binary(Body)}
;
check_response(Other) -> error({bad_response, Other}).

route_key(Prefix)
->
	[Seg || Seg <- binary:split(unicode:characters_to_binary(Prefix), <<"/">>, [global]), Seg =/= <<>>]
.

route_path(Key) -> iolist_to_binary(["/" | lists:join("/", Key)]).

%% ---------------------------------------------------------------------
%% Static files
%% ---------------------------------------------------------------------

serve_static(Req = #{method := Method}, Segments, DocRoot, Fmt) when Method =:= 'GET'; Method =:= 'HEAD'
->
	case lists:all(fun safe_segment/1, Segments) andalso no_links(DocRoot, Segments) of
		true -> serve_path(filename:join([DocRoot | Segments]), Req, Fmt);
		false -> error_page(403, Fmt)
	end
;
serve_static(_Req, _Segments, _DocRoot, Fmt) -> method_not_allowed(Fmt).

%% A folder asked for without its trailing slash (/guide for www/guide/)
%% is redirected to /guide/, so relative links in its index.html resolve
%% inside it rather than one level up.
serve_path(Path, Req = #{path := RawPath, query_string := Query}, Fmt)
->
	case filelib:is_dir(Path) andalso binary:last(RawPath) =/= $/ of
		true -> {301, [{"Location", [RawPath, "/", query_part(Query)]}], <<>>};
		false -> serve_file(index_file(Path), Req, Fmt)
	end
.

query_part(<<>>) -> "";
query_part(Query) -> ["?", Query].

%% Every folder and file on the way down from DocRoot must be real: a
%% symbolic link or a Windows junction could lead anywhere on the disk.
%% Parts that don't exist are left to serve_file/3 (404).
no_links(_Dir, []) -> true;
no_links(Dir, [Seg | Rest])
->
	Path = filename:join(Dir, Seg),
	case file:read_link_info(Path) of
		{ok, #file_info{type = symlink}} -> false;
		_ -> no_links(Path, Rest)
	end
.

method_not_allowed(Fmt)
->
	{405, Headers, Body} = error_page(405, Fmt),
	{405, [{"Allow", "GET, HEAD"} | Headers], Body}
.

%% Refuse anything that could climb out of DocRoot: "..", drive letters,
%% backslashes, and slashes that came in encoded as %2F. Windows drops
%% trailing dots and spaces from names, so "..." or ".. " would act like
%% "..": refuse any segment that ends in one.
%%
%% Hidden files and folders (.env, .git, .htpasswd) are refused too, except
%% .well-known, which certificate checks and security.txt use.
safe_segment(<<".well-known">>) -> true;
safe_segment(<<".", _/binary>>) -> false;
safe_segment(Seg)
->
	Last = binary:last(Seg),
	Last =/= $. andalso Last =/= $\s
		andalso binary:match(Seg, [<<"/">>, <<"\\">>, <<":">>, <<0>>]) =:= nomatch
.

index_file(File)
->
	case filelib:is_dir(File) of
		true -> filename:join(File, "index.html");
		false -> File
	end
.

%% read_link_info, not read_file_info: an index.html that is a link counts
%% as a link too.
serve_file(File, #{headers := Headers}, Fmt)
->
	case file:read_link_info(File, [{time, posix}]) of
		{ok, #file_info{type = regular, size = Size, mtime = MTime}} -> file_response(File, Size, MTime, Headers, Fmt);
		{ok, #file_info{type = symlink}} -> error_page(403, Fmt);
		{ok, _NotAFile} -> error_page(404, Fmt);
		{error, Reason} when Reason =:= enoent; Reason =:= enotdir; Reason =:= einval -> error_page(404, Fmt);
		{error, eacces} -> error_page(403, Fmt);
		{error, _} -> error_page(500, Fmt)
	end
.

%% The ETag and Last-Modified come from the file's size and modification
%% time, so they change whenever the file does. Cache-Control: no-cache
%% lets browsers keep a copy but ask each time; the answer is usually a
%% short 304.
file_response(File, Size, MTime, Headers, Fmt)
->
	Type = content_type(File),
	Gzip = wants_gzip(Type, Size, Headers),
	ETag = etag(Size, MTime, Gzip),
	Vary = case compressible(Type) of
		true -> [{"Vary", "Accept-Encoding"}];
		false -> []
	end,
	Cache = [{"ETag", ETag}, {"Last-Modified", http_date(MTime)}, {"Cache-Control", "no-cache"} | Vary],
	case {not_modified(Headers, ETag, MTime), Gzip} of
		{true, _} -> {304, Cache, <<>>};
		{false, true} -> gzip_response(File, Type, Cache, Fmt);
		{false, false} -> plain_response(File, Size, Type, Cache, ETag, Headers)
	end
.

%% Read whole and compressed: only text files up to ?GZIP_MAX get here.
gzip_response(File, Type, Cache, Fmt)
->
	case file:read_file(File) of
		{ok, Data} -> {200, [{"Content-Type", Type}, {"Content-Encoding", "gzip"} | Cache], zlib:gzip(Data)};
		{error, _} -> error_page(500, Fmt)
	end
.

%% Streamed from the file: all of it, or the one range asked for.
plain_response(File, Size, Type, Cache, ETag, Headers)
->
	Base = [{"Content-Type", Type}, {"Accept-Ranges", "bytes"} | Cache],
	case range(Headers, Size, ETag) of
		full -> {200, Base, {file, File, 0, Size}};
		{From, To}
		->
			ContentRange = io_lib:format("bytes ~B-~B/~B", [From, To, Size]),
			{206, [{"Content-Range", ContentRange} | Base], {file, File, From, To - From + 1}};
		unsatisfiable -> {416, [{"Content-Range", io_lib:format("bytes */~B", [Size])} | Base], <<>>}
	end
.

etag(Size, MTime, Gzip)
->
	Suffix = case Gzip of
		true -> "-gz";
		false -> ""
	end,
	iolist_to_binary(io_lib:format("\"~.16b-~.16b~s\"", [Size, MTime, Suffix]))
.

%% If-None-Match wins over If-Modified-Since (RFC 9110, 13.2.2).
not_modified(Headers, ETag, MTime)
->
	case header(<<"if-none-match">>, Headers) of
		undefined
		->
			case parse_http_date(header(<<"if-modified-since">>, Headers)) of
				{ok, Since} -> MTime =< Since;
				error -> false
			end;
		Tags
		->
			Wanted = [weak_free(twbs_text:trim(Tag)) || Tag <- binary:split(Tags, <<",">>, [global])],
			lists:member(<<"*">>, Wanted) orelse lists:member(ETag, Wanted)
	end
.

%% W/"abc" and "abc" are the same tag for If-None-Match.
weak_free(<<"W/", Tag/binary>>) -> Tag;
weak_free(Tag) -> Tag.

%% A single "bytes=From-To", "bytes=From-" or "bytes=-Last". Several ranges,
%% other units, a malformed header, or an If-Range for an older version of
%% the file all mean: send the whole file.
range(Headers, Size, ETag)
->
	case {header(<<"range">>, Headers), header(<<"if-range">>, Headers)} of
		{undefined, _} -> full;
		{Range, IfRange} when IfRange =:= undefined; IfRange =:= ETag -> parse_range(Range, Size);
		_ -> full
	end
.

parse_range(<<"bytes=", Spec/binary>>, Size)
->
	case binary:split(Spec, <<"-">>) of
		[From, To] -> byte_range(range_number(From), range_number(To), Size);
		_ -> full
	end
;
parse_range(_Range, _Size) -> full.

range_number(<<>>) -> none;
range_number(Text)
->
	try binary_to_integer(twbs_text:trim(Text)) of
		N when N >= 0 -> N;
		_ -> bad
	catch
		error:badarg -> bad
	end
.

byte_range(bad, _To, _Size) -> full;
byte_range(_From, bad, _Size) -> full;
byte_range(none, none, _Size) -> full;
byte_range(none, _Last, 0) -> unsatisfiable;
byte_range(none, 0, _Size) -> unsatisfiable;
byte_range(none, Last, Size) -> {max(0, Size - Last), Size - 1};
byte_range(From, _To, Size) when From >= Size -> unsatisfiable;
byte_range(From, none, Size) -> {From, Size - 1};
byte_range(From, To, _Size) when To < From -> full;
byte_range(From, To, Size) -> {From, min(To, Size - 1)}.

wants_gzip(Type, Size, Headers)
->
	compressible(Type) andalso Size >= ?GZIP_MIN andalso Size =< ?GZIP_MAX
		andalso header(<<"range">>, Headers) =:= undefined
		andalso accepts_gzip(header(<<"accept-encoding">>, Headers))
.

compressible("text/" ++ _) -> true;
compressible("application/json" ++ _) -> true;
compressible("application/yaml" ++ _) -> true;
compressible("image/svg+xml" ++ _) -> true;
compressible("application/xml" ++ _) -> true;
compressible("application/wasm" ++ _) -> true;
compressible("application/manifest+json" ++ _) -> true;
compressible(_Type) -> false.

%% A handler's answer of ?GZIP_MIN bytes or more in a text type is gzipped
%% for clients that accept it, unless the handler encoded it itself. A
%% strong ETag becomes weak: the bytes sent differ from the handler's.
compress(Response = {Status, RespHeaders, Body}, Headers, true)
	when is_binary(Body), byte_size(Body) >= ?GZIP_MIN, Status =/= 206
->
	Type = response_header(<<"content-type">>, RespHeaders),
	Plain = response_header(<<"content-encoding">>, RespHeaders) =:= undefined,
	case Plain andalso Type =/= undefined andalso compressible(Type) of
		false -> Response;
		true
		->
			Vary = {"Vary", "Accept-Encoding"},
			case accepts_gzip(header(<<"accept-encoding">>, Headers)) of
				true
				->
					Gzipped = [{"Content-Encoding", "gzip"}, Vary | [weak_etag(Header) || Header <- RespHeaders]],
					{Status, Gzipped, zlib:gzip(Body)};
				false -> {Status, [Vary | RespHeaders], Body}
			end
	end
;
compress(Response, _Headers, _Compress) -> Response.

%% The value of a header a handler set, as a lower case string.
response_header(Name, RespHeaders)
->
	case [Value || {Key, Value} <- RespHeaders, header_key(Key) =:= Name] of
		[Value | _] -> binary_to_list(twbs_text:lower(Value));
		[] -> undefined
	end
.

weak_etag(Header = {Name, Value})
->
	case {header_key(Name), iolist_to_binary(Value)} of
		{<<"etag">>, <<"W/", _/binary>>} -> Header;
		{<<"etag">>, ETag} -> {Name, <<"W/", ETag/binary>>};
		_ -> Header
	end
.

%% "gzip, deflate, br" or "gzip;q=0.8" yes; "gzip;q=0" or "identity" no.
accepts_gzip(undefined) -> false;
accepts_gzip(Value) -> lists:any(fun is_gzip/1, binary:split(twbs_text:lower(Value), <<",">>, [global])).

is_gzip(Coding)
->
	case [twbs_text:trim(Part) || Part <- binary:split(Coding, <<";">>, [global])] of
		[Name | Params] when Name =:= <<"gzip">>; Name =:= <<"*">> -> not quality_zero(Params);
		_ -> false
	end
.

quality_zero(Params) -> lists:member(Params, [[<<"q=0">>], [<<"q=0.0">>], [<<"q=0.00">>], [<<"q=0.000">>]]).

content_type(File) -> mime(twbs_text:lower(extension(File))).

%% The extension as bytes: the path's segments are whatever the client
%% sent, not always UTF-8.
extension(File)
->
	case filename:extension(File) of
		Ext when is_binary(Ext) -> Ext;
		Ext -> unicode:characters_to_binary(Ext)
	end
.

mime(<<".html">>) -> "text/html; charset=utf-8";
mime(<<".htm">>) -> "text/html; charset=utf-8";
mime(<<".css">>) -> "text/css; charset=utf-8";
mime(<<".js">>) -> "text/javascript; charset=utf-8";
mime(<<".mjs">>) -> "text/javascript; charset=utf-8";
mime(<<".map">>) -> "application/json";
mime(<<".webmanifest">>) -> "application/manifest+json";
mime(<<".wasm">>) -> "application/wasm";
mime(<<".xml">>) -> "application/xml";
mime(<<".csv">>) -> "text/csv; charset=utf-8";
mime(<<".md">>) -> "text/markdown; charset=utf-8";
mime(<<".pdf">>) -> "application/pdf";
mime(<<".zip">>) -> "application/zip";
mime(<<".woff2">>) -> "font/woff2";
mime(<<".woff">>) -> "font/woff";
mime(<<".ttf">>) -> "font/ttf";
mime(<<".otf">>) -> "font/otf";
mime(<<".avif">>) -> "image/avif";
mime(<<".mp4">>) -> "video/mp4";
mime(<<".webm">>) -> "video/webm";
mime(<<".mp3">>) -> "audio/mpeg";
mime(<<".ogg">>) -> "audio/ogg";
mime(<<".wav">>) -> "audio/wav";
mime(<<".json">>) -> "application/json";
mime(<<".txt">>) -> "text/plain; charset=utf-8";
mime(<<".yaml">>) -> "application/yaml";
mime(<<".yml">>) -> "application/yaml";
mime(<<".svg">>) -> "image/svg+xml";
mime(<<".png">>) -> "image/png";
mime(<<".jpg">>) -> "image/jpeg";
mime(<<".jpeg">>) -> "image/jpeg";
mime(<<".gif">>) -> "image/gif";
mime(<<".webp">>) -> "image/webp";
mime(<<".ico">>) -> "image/x-icon";
mime(_) -> "application/octet-stream".

%% ---------------------------------------------------------------------
%% Responses
%% ---------------------------------------------------------------------

%% Errors twbs answers itself: JSON for clients that send or ask for
%% JSON, an HTML page for everyone else (browsers, plain curl).
error_page(Status, json)
->
	Body = iolist_to_binary(json:encode(#{status => Status, error => list_to_binary(reason(Status))})),
	{Status, [{"Content-Type", "application/json"}], Body}
;
error_page(Status, html)
->
	Title = [integer_to_list(Status), " ", reason(Status)],
	Body = iolist_to_binary([
		"<!DOCTYPE html>\n<html><head><title>", Title, "</title></head>\n",
		"<body><h1>", Title, "</h1></body></html>\n"]),
	{Status, [{"Content-Type", "text/html; charset=utf-8"}], Body}
.

error_format(Headers)
->
	Wanted = [<<"accept">>, <<"content-type">>],
	Values = [twbs_text:lower(Value) || {Name, Value} <- Headers, lists:member(Name, Wanted)],
	case lists:any(fun mentions_json/1, Values) of
		true -> json;
		false -> html
	end
.

mentions_json(Value) -> binary:match(Value, <<"json">>) =/= nomatch.

%% Returns how many body bytes were sent, for the access log. Body is a
%% binary, {file, File, Offset, Length} for part of a file, or {stream,
%% Producer, Framing} for a handler's streamed body.
send_response(Conn, Method, {Status, Headers, Body}, KeepAlive)
->
	Connection = case {Body, KeepAlive} of
		{{websocket, _, _, _}, _} -> "Upgrade";
		{_, true} -> "keep-alive";
		{_, false} -> "close"
	end,
	%% 204 and 304 responses never carry a body or a Content-Length.
	NoBody = Status =:= 204 orelse Status =:= 304,
	Length = case {NoBody, Body} of
		{true, _} -> [];
		{false, {stream, _, chunked}} -> [{"Transfer-Encoding", "chunked"}];
		{false, {stream, _, close}} -> [];
		{false, {websocket, _, _, _}} -> [];
		{false, _} -> [{"Content-Length", integer_to_list(body_length(Body))}]
	end,
	AllHeaders = [{"Date", http_date()}, {"Server", "twbs"}, {"Connection", Connection}] ++ Length ++ Headers,
	StatusLine = ["HTTP/1.1 ", integer_to_list(Status), " ", reason(Status), "\r\n"],
	Head = [StatusLine, [[Name, ": ", Value, "\r\n"] || {Name, Value} <- AllHeaders], "\r\n"],
	case {Method =:= 'HEAD' orelse NoBody, Body} of
		{true, _}
		->
			_ = sock_send(Conn, Head),
			0;
		{false, {file, _File, _Offset, _Length}}
		->
			_ = sock_send(Conn, Head),
			send_file(Conn, Body);
		{false, {stream, Producer, Framing}}
		->
			_ = sock_send(Conn, Head),
			run_stream(Conn, Producer, Framing);
		{false, {websocket, Module, Arg, Opts}}
		->
			_ = sock_send(Conn, Head),
			twbs_ws:run(Conn, Module, Arg, Opts);
		{false, _}
		->
			_ = sock_send(Conn, [Head, Body]),
			byte_size(Body)
	end
.

body_length({file, _File, _Offset, Length}) -> Length;
body_length(Body) -> byte_size(Body).

%% The producer runs in the connection process, so it can receive the
%% messages it streams out. If it crashes the head has already gone, so
%% all the client can be told is the connection closing early.
run_stream(Conn, Producer, Framing)
->
	put(?STREAM_BYTES, 0),
	try Producer({twbs_stream, Conn, Framing}) of
		_ -> end_stream(Conn, Framing)
	catch
		Class:Reason:Stack
		->
			logger:error("twbs: streamed response failed: ~p:~p ~p", [Class, Reason, Stack], ?LOG),
			_ = sock_close(Conn),
			ok
	end,
	erase(?STREAM_BYTES)
.

end_stream(Conn, chunked) -> _ = sock_send(Conn, "0\r\n\r\n"), ok;
end_stream(_Conn, close) -> ok.

count_stream_bytes(Size)
->
	case get(?STREAM_BYTES) of
		undefined -> ok;
		Sent -> _ = put(?STREAM_BYTES, Sent + Size), ok
	end
.

%% id, event and retry, then the data one line each; a field's own line
%% breaks would end it early, so they are dropped from all but data.
event_lines(Event)
->
	Fields = [{Name, maps:get(Key, Event)} || {Key, Name} <- [{id, "id"}, {event, "event"}], maps:is_key(Key, Event)],
	Retry = [["retry: ", integer_to_list(Ms), "\n"] || {ok, Ms} <- [maps:find(retry, Event)], is_integer(Ms)],
	Comment = [[": ", one_line(Text), "\n"] || {ok, Text} <- [maps:find(comment, Event)]],
	Data = case maps:find(data, Event) of
		{ok, Text} -> [["data: ", Line, "\n"] || Line <- data_lines(Text)];
		error -> []
	end,
	[Comment, [[Name, ": ", one_line(Value), "\n"] || {Name, Value} <- Fields], Retry, Data]
.

one_line(Text) -> binary:replace(iolist_to_binary(Text), [<<"\r">>, <<"\n">>], <<>>, [global]).

data_lines(Text) -> binary:split(iolist_to_binary(Text), [<<"\r\n">>, <<"\n">>, <<"\r">>], [global]).

%% sendfile hands the copying to the operating system over plain TCP; TLS
%% has to encrypt every byte, so there the file is read in chunks. The
%% file is opened raw first: sendfile given a file name fails with badarg
%% on Windows.
send_file(Conn, {file, File, Offset, Length})
->
	case file:open(File, [read, raw, binary]) of
		{ok, Fd}
		->
			Sent = send_open_file(Conn, Fd, Offset, Length),
			_ = file:close(Fd),
			Sent;
		{error, _} -> 0
	end
.

send_open_file({gen_tcp, Sock}, Fd, Offset, Length)
->
	case file:sendfile(Fd, Sock, Offset, Length, []) of
		{ok, Sent} -> Sent;
		{error, _} -> 0
	end
;
send_open_file(Conn = {ssl, _Sock}, Fd, Offset, Length) -> send_chunks(Conn, Fd, Offset, Length, 0).

send_chunks(_Conn, _Fd, _Offset, 0, Sent) -> Sent;
send_chunks(Conn, Fd, Offset, Left, Sent)
->
	case file:pread(Fd, Offset, min(Left, ?FILE_CHUNK)) of
		{ok, Data}
		->
			case sock_send(Conn, Data) of
				ok -> send_chunks(Conn, Fd, Offset + byte_size(Data), Left - byte_size(Data), Sent + byte_size(Data));
				{error, _} -> Sent
			end;
		_ -> Sent
	end
.

reason(101) -> "Switching Protocols";
reason(200) -> "OK";
reason(201) -> "Created";
reason(202) -> "Accepted";
reason(204) -> "No Content";
reason(206) -> "Partial Content";
reason(301) -> "Moved Permanently";
reason(302) -> "Found";
reason(303) -> "See Other";
reason(304) -> "Not Modified";
reason(307) -> "Temporary Redirect";
reason(308) -> "Permanent Redirect";
reason(400) -> "Bad Request";
reason(401) -> "Unauthorized";
reason(403) -> "Forbidden";
reason(404) -> "Not Found";
reason(405) -> "Method Not Allowed";
reason(406) -> "Not Acceptable";
reason(408) -> "Request Timeout";
reason(409) -> "Conflict";
reason(410) -> "Gone";
reason(412) -> "Precondition Failed";
reason(413) -> "Content Too Large";
reason(414) -> "URI Too Long";
reason(415) -> "Unsupported Media Type";
reason(416) -> "Range Not Satisfiable";
reason(417) -> "Expectation Failed";
reason(422) -> "Unprocessable Content";
reason(429) -> "Too Many Requests";
reason(431) -> "Request Header Fields Too Large";
reason(500) -> "Internal Server Error";
reason(501) -> "Not Implemented";
reason(502) -> "Bad Gateway";
reason(503) -> "Service Unavailable";
reason(504) -> "Gateway Timeout";
%% The reason text is optional in HTTP/1.1; an empty one is valid.
reason(_) -> "".

%% Every response carries the time it was made (RFC 9110, 6.6.1), in the
%% form "Tue, 01 Dec 2026 19:12:10 GMT".
http_date() -> http_date(erlang:system_time(second)).

http_date(Posix)
->
	{{Year, Month, Day}, {Hour, Minute, Second}} = calendar:system_time_to_universal_time(Posix, second),
	WeekDay = day_name(calendar:day_of_the_week(Year, Month, Day)),
	Format = "~s, ~2..0B ~s ~4..0B ~2..0B:~2..0B:~2..0B GMT",
	io_lib:format(Format, [WeekDay, Day, month_name(Month), Year, Hour, Minute, Second])
.

day_name(N) -> element(N, {"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}).

month_name(N) -> element(N, {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}).

%% "Tue, 01 Dec 2026 19:12:10 GMT" -> {ok, Posix}; error for anything else.
parse_http_date(<<_WeekDay:3/binary, ", ", Day:11/binary, " ", Clock:8/binary, " GMT">>)
->
	try
		<<D:2/binary, " ", Mon:3/binary, " ", Y:4/binary>> = Day,
		<<H:2/binary, ":", Mi:2/binary, ":", S:2/binary>> = Clock,
		Date = {binary_to_integer(Y), month_number(Mon), binary_to_integer(D)},
		Time = {binary_to_integer(H), binary_to_integer(Mi), binary_to_integer(S)},
		{ok, calendar:datetime_to_gregorian_seconds({Date, Time}) - ?UNIX_EPOCH}
	catch
		_:_ -> error
	end
;
parse_http_date(_Value) -> error.

month_number(<<"Jan">>) -> 1;
month_number(<<"Feb">>) -> 2;
month_number(<<"Mar">>) -> 3;
month_number(<<"Apr">>) -> 4;
month_number(<<"May">>) -> 5;
month_number(<<"Jun">>) -> 6;
month_number(<<"Jul">>) -> 7;
month_number(<<"Aug">>) -> 8;
month_number(<<"Sep">>) -> 9;
month_number(<<"Oct">>) -> 10;
month_number(<<"Nov">>) -> 11;
month_number(<<"Dec">>) -> 12.

%% ---------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------

%% <project>/www, found from where twbs.beam was loaded (<project>/ebin),
%% so it works whichever directory erl was started in.
default_docroot()
->
	case code:which(?MODULE) of
		Beam when is_list(Beam)
		->
			ProjectDir = filename:dirname(filename:dirname(filename:absname(Beam))),
			filename:join(ProjectDir, "www");
		_ -> filename:absname("www")
	end
.
