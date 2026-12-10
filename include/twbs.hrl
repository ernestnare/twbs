%% Macros shared by twbs's modules.

-ifndef(TWBS_HRL).
-define(TWBS_HRL, true).

-define(DEFAULT_PORT, 8080).
-define(DEFAULT_TLS_PORT, 8443).
-define(DEFAULT_MAX_CONNECTIONS, 1024).
-define(DEFAULT_ACCEPTORS, 10).
-define(GZIP_MIN, 1024).             % smaller text files aren't worth gzipping
-define(GZIP_MAX, 1048576).          % bigger ones are streamed as they are
-define(FILE_CHUNK, 65536).          % bytes per read and write when sending a file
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
	ip, auth, cors, access_log, limits, security_headers, csp, coop, coep, corp, permissions_policy, hsts,
	trusted_proxies, rate_limit, compress, health, metrics, validate_responses, upload_dir, acceptors,
	middleware, secret, session, csrf, log_format, cache_control, hosts, file_cache]).
%% backlog: connections the system holds for an acceptor to pick up. The
%% default, 5, drops the rest of a burst of new connections.
-define(SOCK_OPTS, [binary, {packet, http_bin}, {active, false}, {reuseaddr, true}, {backlog, 1024}]).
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
	handler_timeout => 30000,        % for a handler's answer, then 504
	send_timeout => 30000}).         % for one write to a client that doesn't read

-define(SECURITY_HEADERS, [
	{"X-Content-Type-Options", "nosniff"},
	{"X-Frame-Options", "DENY"},
	{"Referrer-Policy", "strict-origin-when-cross-origin"}]).
%% In every Content-Security-Policy with security_headers on, unless the
%% policy has a frame-ancestors of its own.
-define(NO_FRAMING, "frame-ancestors 'none'").
%% Options whose value, once checked, is sent as it is, and their headers.
-define(OPTION_HEADERS, [
	{coop, "Cross-Origin-Opener-Policy"},
	{coep, "Cross-Origin-Embedder-Policy"},
	{corp, "Cross-Origin-Resource-Policy"},
	{permissions_policy, "Permissions-Policy"}]).
%% One feature in a Permissions-Policy: camera=(), fullscreen=self or
%% geolocation=(self "https://maps.example"), maybe with ;report-to=name.
-define(PERMISSION, [
	"^[a-z][a-z0-9-]*=",
	"(?:(?<source>\\*|self|src|\"[^\"]+\")|\\( *(?:(?&source)(?: +(?&source))*)? *\\))",
	"(?:; *report-to=[A-Za-z0-9_-]+)?$"]).
%% A Host header's value: a name or IPv4 address, or an IPv6 address in
%% brackets, then maybe a port.
-define(HOST_PATTERN, "^(?:\\[[0-9A-Fa-f:.]+\\]|[A-Za-z0-9._~!$&'()*+,;=%-]*)(?::[0-9]*)?$").
%% Headers a response gets from twbs alone: a handler's copies would
%% contradict the framing twbs sends.
-define(FRAMING_HEADERS, [<<"content-length">>, <<"transfer-encoding">>, <<"connection">>]).
%% What OPTIONS * is told the server can do.
-define(SERVER_METHODS, "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS").
-define(CALL_TIMEOUT, 5000).
-define(ROUTES, twbs_routes).
-define(CONNS, twbs_connections).
-define(RATES, twbs_rates).
-define(FILES, twbs_files).
-define(SMALL_FILE, 32768).          % files up to this are kept in the file cache whole
-define(FILE_CACHE_SIZE, 1024).      % entries at most; when full it starts over
-define(GZIPS, twbs_gzips).
-define(GZIP_CACHE, 33554432).       % bytes of gzipped static files kept; when full it starts over
-define(CERT_CHECK, 30000).          % ms between looks at the certificate files
-define(STREAM_BYTES, twbs_stream_bytes).
-define(SSE_HEARTBEAT, 15000).       % ms an SSE stream may stay quiet before twbs sends a comment line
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

-endif.
