-module(twbs_features_tests).

%% Features that need server options of their own, so each test starts a
%% server with them and stops it after: reverse proxies, rate limits,
%% /healthz and /metrics, certificate reload, gzip for handlers, streaming
%% and Server-Sent Events, WebSockets, uploads and response validation.

-include_lib("eunit/include/eunit.hrl").

%% Event handlers, called through fun ?MODULE:Name/4.
-export([forward_event/4, crash_event/4]).

-import(twbs_test_lib, [req/2, req/3, req/4, raw/1, header/2, ws_open/2, ws_send/3, ws_recv/1, form/1]).

-define(ROUTES, [{"/t", twbs_test_handler}]).
-define(SECRET, {"Authorization", "Bearer secret"}).
-define(FORM, {"Content-Type", "multipart/form-data; boundary=XyZ"}).

features_test_()
->
	{timeout, 120, [
		{"X-Forwarded-For and -Proto only from trusted proxies", ?_test(proxies())},
		{"rate limit per client, /healthz exempt", ?_test(with(rate_options(), fun rate_limit/0))},
		{"failed logins block even good tokens", ?_test(with(login_options(), fun login_limit/0))},
		{"IPv6 clients counted by /64", ?_test(with(ipv6_options(), fun ipv6_limit/0))},
		{"connections per client", ?_test(with(client_options(), fun client_connections/0))},
		{"trusted proxies' connections not limited", ?_test(with(proxy_options(), fun proxy_connections/0))},
		{"/healthz and /metrics", ?_test(health_and_metrics())},
		{"events for monitoring", ?_test(with(#{}, fun monitoring_events/0))},
		{"middleware in order, before auth", ?_test(with(middleware_options(), fun middleware/0))},
		{"path parameters in routes and auth", ?_test(with(param_options(), fun path_params/0))},
		{"request ids", ?_test(with(#{trusted_proxies => [{127, 0, 0, 1}]}, fun request_ids/0))},
		{"request ids from clients replaced", ?_test(with(#{}, fun untrusted_request_ids/0))},
		{"Cache-Control rules for static files", ?_test(cache_rules())},
		{"static file lookups cached for file_cache ms", ?_test(file_cache())},
		{"virtual hosts", ?_test(virtual_hosts())},
		{"Content-Security-Policy", ?_test(with(#{csp => "default-src 'self'"}, fun csp/0))},
		{"cross-origin isolation headers", ?_test(with(#{}, fun isolation/0))},
		{"Permissions-Policy", ?_test(with(#{}, fun permissions/0))},
		{"options changed while running", ?_test(with(#{}, fun reconfigure/0))},
		{"JSON access log", ?_test(json_log())},
		{"request lines on the console only without access_log", ?_test(console_requests())},
		{"refused connections reported", ?_test(with(client_options(), fun refused_event/0))},
		{"certificates reloaded", ?_test(certificates())},
		{"TLS: strong suites in the server's order, no renegotiation", ?_test(tls_settings())},
		{"gzip for handler answers", ?_test(with(#{}, fun gzip/0))},
		{"gzip can be turned off", ?_test(with(#{compress => false}, fun no_gzip/0))},
		{"streamed answers", ?_test(with(#{}, fun streams/0))},
		{"Server-Sent Events", ?_test(with(#{}, fun events/0))},
		{"SSE heartbeats, and a gone client noticed", ?_test(with(#{}, fun sse_heartbeat/0))},
		{"streams told when the server stops", ?_test(stopping_streams())},
		{"WebSocket frames", ?_test(with(#{}, fun websocket/0))},
		{"WebSocket errors close the connection", ?_test(with(#{}, fun websocket_errors/0))},
		{"WebSocket handshake checks", ?_test(with(#{}, fun websocket_handshake/0))},
		{"WebSockets closed when the server stops", ?_test(websocket_stop())},
		{"uploads beyond max_body", ?_test(with(upload_options(), fun uploads/0))},
		{"upload_dir, forgotten uploads removed", ?_test(upload_dir())},
		{"multipart parsing", ?_test(multipart())},
		{"multipart from a file, delimiter across reads", ?_test(multipart_file())},
		{"answers checked against OpenAPI", ?_test(response_checks())},
		{"mismatched answers logged", ?_test(with(#{validate_responses => true}, fun response_logged/0))}]}
.

with(Opts, Test) -> with(Opts, Test, []).

%% Runs Test(Args...) with a server started with Opts on top of the test
%% routes.
with(Opts, Test, Args)
->
	Base = #{port => twbs_test_lib:port(), docroot => twbs_test_lib:tmp_dir(), routes => ?ROUTES},
	{ok, _} = twbs:start(maps:merge(Base, Opts)),
	try
		apply(Test, Args)
	after
		ok = twbs:stop()
	end
.

json(Body) -> json:decode(Body).

%% ---------------------------------------------------------------------
%% Reverse proxies
%% ---------------------------------------------------------------------

proxies()
->
	with(#{}, fun untrusted/0),
	with(#{trusted_proxies => [{{127, 0, 0, 0}, 8}]}, fun trusted/0),
	%% A client behind a proxy that isn't trusted can't pretend.
	with(#{trusted_proxies => [{10, 0, 0, 1}]}, fun untrusted/0),
	?assertEqual({error, {bad_option, trusted_proxies}}, twbs:start(#{trusted_proxies => [nonsense]})),
	?assertEqual({error, {bad_option, trusted_proxies}}, twbs:start(#{trusted_proxies => [{{10, 0, 0, 0}, 33}]}))
.

untrusted()
->
	{200, _, Body} = req("GET", "/t/x", [{"X-Forwarded-For", "6.6.6.6"}, {"X-Forwarded-Proto", "https"}]),
	?assertMatch(#{<<"client">> := <<"127.0.0.1">>, <<"scheme">> := <<"http">>}, json(Body))
.

trusted()
->
	Headers = [{"X-Forwarded-For", "6.6.6.6, 203.0.113.7, 127.0.0.5"}, {"X-Forwarded-Proto", "https"}],
	{200, _, Body} = req("GET", "/t/x", Headers),
	?assertMatch(#{<<"client">> := <<"203.0.113.7">>, <<"scheme">> := <<"https">>}, json(Body)),
	%% A proxy that adds to X-Forwarded-Proto leaves the client's own value on
	%% the left: the scheme is the one the proxy the client reached added.
	{200, _, Added} = req("GET", "/t/x", [{"X-Forwarded-Proto", "https, http"}]),
	?assertMatch(#{<<"scheme">> := <<"http">>}, json(Added)),
	Chain = [{"X-Forwarded-For", "203.0.113.7, 127.0.0.5"}, {"X-Forwarded-Proto", "http, https, http"}],
	{200, _, Two} = req("GET", "/t/x", Chain),
	?assertMatch(#{<<"client">> := <<"203.0.113.7">>, <<"scheme">> := <<"https">>}, json(Two)),
	{200, _, Body6} = req("GET", "/t/x", [{"X-Forwarded-For", "[2001:db8::1]:4711"}]),
	?assertMatch(#{<<"client">> := <<"2001:db8::1">>}, json(Body6))
.

%% ---------------------------------------------------------------------
%% Rate limits. Windows of an hour, so the test can't straddle two.
%% ---------------------------------------------------------------------

rate_options() -> #{rate_limit => #{requests => 3, per => 3600}}.

rate_limit()
->
	[?assertMatch({200, _, _}, req("GET", "/healthz")) || _ <- lists:seq(1, 5)],
	[?assertMatch({200, _, _}, req("GET", "/t/x")) || _ <- lists:seq(1, 3)],
	{429, Headers, _} = req("GET", "/t/x"),
	Wait = binary_to_integer(header("retry-after", Headers)),
	?assert(Wait >= 1 andalso Wait =< 3600),
	?assertMatch({429, _, _}, req("GET", "/nothing.txt")),
	?assertMatch({200, _, _}, req("GET", "/healthz"))
.

login_options() -> #{rate_limit => #{per => 3600, auth_failures => 2}, auth => [{"/t/private", ["secret"]}]}.

-define(AUTH_EVENTS, [[twbs, auth, failure], [twbs, auth, blocked], [twbs, request, rate_limited]]).

%% Every refused token is an event; reaching auth_failures is one more,
%% and a warning in the log; the 429s after it say why.
login_limit()
->
	ok = twbs_events:attach(test_auth, ?AUTH_EVENTS, fun ?MODULE:forward_event/4, self()),
	ok = twbs_test_lib:capture_logs(),
	try
		login_checks()
	after
		ok = twbs_events:detach(test_auth),
		twbs_test_lib:stop_capture()
	end,
	?assertMatch({error, {bad_rate_limit, per}}, twbs:start(#{rate_limit => #{per => 0}})),
	?assertMatch({error, {unknown_rate_limit, burst}}, twbs:start(#{rate_limit => #{burst => 1}}))
.

login_checks()
->
	?assertMatch({200, _, _}, req("GET", "/t/private", [?SECRET])),
	?assertMatch({401, _, _}, req("GET", "/t/private", [{"Authorization", "Bearer guess1"}])),
	Guess = #{reason => bad_token, method => 'GET', path => <<"/t/private">>, client => {127, 0, 0, 1}},
	{[twbs, auth, failure], #{}, GuessMeta} = next_event(),
	?assertEqual(Guess, maps:with(maps:keys(Guess), GuessMeta)),
	?assertMatch(#{request_id := _}, GuessMeta),
	?assertMatch({401, _, _}, req("GET", "/t/private")),
	?assertMatch({[twbs, auth, failure], _, #{reason := no_token}}, next_event()),
	{[twbs, auth, blocked], #{failures := 2, seconds := Seconds}, #{client := {127, 0, 0, 1}}} = next_event(),
	?assert(Seconds > 0 andalso Seconds =< 3600),
	?assertMatch({warning, _}, twbs_test_lib:logged(<<"127.0.0.1 locked out">>, 2000)),
	?assertMatch({429, _, _}, req("GET", "/t/private", [?SECRET])),
	?assertMatch({[twbs, request, rate_limited], _, #{reason := auth_failures}}, next_event()),
	%% One lockout per window: further guesses are refused, not counted again.
	?assertMatch({429, _, _}, req("GET", "/t/private", [{"Authorization", "Bearer guess2"}])),
	?assertMatch({[twbs, request, rate_limited], _, #{reason := auth_failures}}, next_event()),
	%% Paths without auth are still open to the client.
	?assertMatch({200, _, _}, req("GET", "/t/public")),
	?assertEqual(timeout, next_event())
.

ipv6_options()
->
	#{trusted_proxies => [{{127, 0, 0, 0}, 8}], rate_limit => #{requests => 2, per => 3600}}
.

%% Addresses in one /64 share a counter; an IPv4 address mapped into IPv6
%% shares the IPv4 address's.
ipv6_limit()
->
	?assertEqual(200, from("2001:db8::1")),
	?assertEqual(200, from("2001:db8::2")),
	?assertEqual(429, from("2001:db8::3")),
	?assertEqual(200, from("2001:db8:0:1::1")),
	?assertEqual(200, from("::ffff:203.0.113.9")),
	?assertEqual(200, from("203.0.113.9")),
	?assertEqual(429, from("203.0.113.9"))
.

from(Address)
->
	{Status, _, _} = req("GET", "/t/x", [{"X-Forwarded-For", Address}]),
	Status
.

%% Two kept-alive connections from 127.0.0.1 at most; a third gets 503,
%% and once one closes there is room again.
client_options() -> #{limits => #{max_client_connections => 2}}.

client_connections()
->
	First = kept_open(),
	_Second = kept_open(),
	Third = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Third, "GET", "/t/x", []),
	?assertMatch({503, _, _}, twbs_test_lib:recv_response(Third)),
	ok = gen_tcp:close(Third),
	ok = gen_tcp:close(First),
	?assertEqual(200, retry_until_open(20)),
	?assertMatch({error, {bad_limit, max_client_connections}}, twbs:start(#{limits => #{max_client_connections => 0}}))
.

proxy_options() -> #{trusted_proxies => [{127, 0, 0, 1}], limits => #{max_client_connections => 1}}.

proxy_connections()
->
	_ = [kept_open() || _ <- lists:seq(1, 3)],
	ok
.

%% A connection with one request answered on it, left open.
kept_open()
->
	Sock = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Sock, "GET", "/t/x", []),
	{200, _, _} = twbs_test_lib:recv_response(Sock),
	Sock
.

%% The server notices a closed connection a moment after the client.
retry_until_open(0) -> gave_up;
retry_until_open(Tries)
->
	case req("GET", "/t/x") of
		{200, _, _} -> 200;
		_
		->
			timer:sleep(50),
			retry_until_open(Tries - 1)
	end
.

%% ---------------------------------------------------------------------
%% /healthz and /metrics
%% ---------------------------------------------------------------------

health_and_metrics()
->
	with(#{}, fun default_pages/0),
	with(#{health => false, metrics => true}, fun metrics/0),
	with(#{metrics => true, auth => [{"/metrics", ["secret"]}]}, fun metrics_auth/0)
.

default_pages()
->
	?assertMatch({200, _, <<"ok\n">>}, req("GET", "/healthz")),
	?assertMatch({200, _, <<>>}, req("HEAD", "/healthz")),
	?assertMatch({405, _, _}, req("POST", "/healthz")),
	%% Off unless asked for.
	?assertMatch({404, _, _}, req("GET", "/metrics"))
.

metrics()
->
	?assertMatch({404, _, _}, req("GET", "/healthz")),
	{200, _, _} = req("GET", "/t/x"),
	{200, Headers, Body} = req("GET", "/metrics"),
	?assertEqual(<<"text/plain; version=0.0.4; charset=utf-8">>, header("content-type", Headers)),
	[?assertNotEqual(nomatch, binary:match(Body, Name)) || Name <- [
		<<"# TYPE twbs_requests_total counter">>,
		<<"twbs_requests_total{class=\"2xx\"} ">>,
		<<"twbs_requests_total{class=\"4xx\"} ">>,
		<<"twbs_request_duration_seconds_count ">>,
		<<"twbs_response_bytes_total ">>,
		<<"twbs_rate_limited_total ">>,
		<<"twbs_handler_timeouts_total ">>,
		<<"twbs_auth_failures_total{reason=\"no_token\"} ">>,
		<<"twbs_auth_failures_total{reason=\"bad_token\"} ">>,
		<<"twbs_auth_lockouts_total ">>,
		<<"twbs_open_connections 1\n">>]]
.

%% The counters belong to the VM, so only how much they grow is checked.
metrics_auth()
->
	NoToken = <<"twbs_auth_failures_total{reason=\"no_token\"}">>,
	BadToken = <<"twbs_auth_failures_total{reason=\"bad_token\"}">>,
	{200, _, Before} = req("GET", "/metrics", [?SECRET]),
	?assertMatch({401, _, _}, req("GET", "/metrics")),
	?assertMatch({401, _, _}, req("GET", "/metrics", [{"Authorization", "Bearer guess"}])),
	?assertMatch({401, _, _}, req("GET", "/metrics", [{"Authorization", "Bearer guess"}])),
	{200, _, After} = req("GET", "/metrics", [?SECRET]),
	?assertEqual(1, metric(After, NoToken) - metric(Before, NoToken)),
	?assertEqual(2, metric(After, BadToken) - metric(Before, BadToken))
.

%% The value on the line for Name in a /metrics page.
metric(Body, Name)
->
	Size = byte_size(Name),
	Lines = binary:split(Body, <<"\n">>, [global]),
	[Value] = [Value || <<Line:Size/binary, " ", Value/binary>> <- Lines, Line =:= Name],
	binary_to_integer(Value)
.

%% ---------------------------------------------------------------------
%% Content-Security-Policy
%% ---------------------------------------------------------------------

csp()
->
	Full = <<"default-src 'self'; frame-ancestors 'none'">>,
	?assertEqual({[Full], []}, policies("/t/x")),
	?assertEqual({[Full], []}, policies("/nope")),
	%% A handler's own policy replaces it, and /docs has one for Swagger UI.
	?assertEqual({[<<"img-src *">>], []}, policies("/t/csp")),
	docs_policy(),
	%% A policy's own frame-ancestors stays, however it is written.
	Own = <<"img-src *;Frame-Ancestors 'self'">>,
	ok = twbs:reconfigure(#{csp => Own}),
	?assertEqual({[Own], []}, policies("/t/x")),
	%% Only reported: what is enforced stays as without csp.
	ok = twbs:reconfigure(#{csp => {report_only, "default-src 'self'"}}),
	?assertEqual({[<<"frame-ancestors 'none'">>], [<<"default-src 'self'">>]}, policies("/t/x")),
	?assertEqual({[<<"img-src *">>], []}, policies("/t/csp")),
	%% Without security_headers the policy is sent just as it was given.
	ok = twbs:reconfigure(#{csp => "default-src 'self'", security_headers => false}),
	?assertEqual({[<<"default-src 'self'">>], []}, policies("/t/x")),
	ok = twbs:reconfigure(#{csp => false}),
	?assertEqual({[], []}, policies("/t/x"))
.

%% The policies a path answers with: {Enforced, OnlyReported}.
policies(Path)
->
	{_, Headers, _} = req("GET", Path),
	Enforced = [Policy || {<<"content-security-policy">>, Policy} <- Headers],
	{Enforced, [Policy || {<<"content-security-policy-report-only">>, Policy} <- Headers]}
.

%% The policy names the hash of the inline script that is on the page.
docs_policy()
->
	{200, Headers, Page} = req("GET", "/docs"),
	{match, [Script]} = re:run(Page, "<script>(.*?)</script>", [{capture, all_but_first, binary}]),
	Hash = base64:encode(crypto:hash(sha256, Script)),
	Policy = header("content-security-policy", Headers),
	?assertNotEqual(nomatch, binary:match(Policy, <<"'sha256-", Hash/binary, "'">>)),
	?assertNotEqual(nomatch, binary:match(Policy, <<"frame-ancestors 'none'">>))
.

%% ---------------------------------------------------------------------
%% Cross-origin isolation: coop, coep and corp
%% ---------------------------------------------------------------------

isolation()
->
	?assertEqual([undefined, undefined, undefined], isolation("/t/x")),
	ok = twbs:reconfigure(#{coop => same_origin_allow_popups, corp => same_site}),
	?assertEqual([<<"same-origin-allow-popups">>, undefined, <<"same-site">>], isolation("/t/x")),
	%% They don't depend on security_headers, and errors have them too.
	ok = twbs:reconfigure(#{coop => same_origin, coep => require_corp, security_headers => false}),
	All = [<<"same-origin">>, <<"require-corp">>, <<"same-site">>],
	?assertEqual(All, isolation("/t/x")),
	?assertEqual(All, isolation("/nope")),
	%% A handler's own value wins, and isn't sent twice.
	{200, Headers, _} = req("GET", "/t/shared"),
	?assertEqual([<<"cross-origin">>], [Value || {<<"cross-origin-resource-policy">>, Value} <- Headers])
.

%% The values of the three headers, undefined for one that isn't sent.
isolation(Path)
->
	{_, Headers, _} = req("GET", Path),
	Names = ["cross-origin-opener-policy", "cross-origin-embedder-policy", "cross-origin-resource-policy"],
	[header(Name, Headers) || Name <- Names]
.

%% ---------------------------------------------------------------------
%% Permissions-Policy
%% ---------------------------------------------------------------------

permissions()
->
	?assertEqual([], permissions("/t/x")),
	%% Every form a feature's value can take.
	Policy = <<"camera=(), microphone=self,fullscreen=*, usb=( self );report-to=main, midi=(self \"https://a.test\")">>,
	ok = twbs:reconfigure(#{permissions_policy => Policy}),
	?assertEqual([Policy], permissions("/t/x")),
	?assertEqual([Policy], permissions("/nope")),
	%% A handler's own value wins, and isn't sent twice.
	?assertEqual([<<"camera=(self)">>], permissions("/t/camera"))
.

permissions(Path)
->
	{_, Headers, _} = req("GET", Path),
	[Policy || {<<"permissions-policy">>, Policy} <- Headers]
.

%% ---------------------------------------------------------------------
%% twbs:reconfigure/1
%% ---------------------------------------------------------------------

reconfigure()
->
	Open = kept_open(),
	?assertMatch({404, _, _}, req("GET", "/metrics")),
	{200, Before, _} = req("GET", "/t/x"),
	?assertEqual(<<"DENY">>, header("x-frame-options", Before)),
	Changes = #{metrics => true, security_headers => false, routes => [{"/u", twbs_test_handler}]},
	ok = twbs:reconfigure(Changes),
	?assertMatch({200, _, _}, req("GET", "/metrics")),
	%% A connection opened before takes the new options at its next request.
	ok = twbs_test_lib:send_req(Open, "GET", "/metrics", []),
	?assertMatch({200, _, _}, twbs_test_lib:recv_response(Open)),
	ok = gen_tcp:close(Open),
	%% routes replaces the route table.
	?assertMatch({404, _, _}, req("GET", "/t/x")),
	{200, After, _} = req("GET", "/u/x"),
	?assertEqual(undefined, header("x-frame-options", After)),
	?assertEqual([{<<"/u">>, twbs_test_handler}], twbs:routes()),
	%% Changes add up: auth now, the routes from before stay.
	ok = twbs:reconfigure(#{auth => [{"/u", ["k"]}]}),
	?assertMatch({401, _, _}, req("GET", "/u/x")),
	?assertMatch({200, _, _}, req("GET", "/u/x", [{"Authorization", "Bearer k"}])),
	%% A rate limit turned on while running.
	ok = twbs:reconfigure(#{rate_limit => #{requests => 2, per => 3600}}),
	Key = {"Authorization", "Bearer k"},
	?assertEqual([200, 200, 429], [element(1, req("GET", "/u/x", [Key])) || _ <- lists:seq(1, 3)]),
	%% What can't change, and options that don't check out, leave everything as it was.
	?assertEqual({error, {not_reloadable, port}}, twbs:reconfigure(#{port => 9999})),
	?assertEqual({error, {not_reloadable, acceptors}}, twbs:reconfigure(#{acceptors => 2})),
	?assertEqual({error, {bad_limit, max_body}}, twbs:reconfigure(#{limits => #{max_body => 0}})),
	?assertEqual({error, {unknown_option, colour}}, twbs:reconfigure(#{colour => blue})),
	?assertMatch({429, _, _}, req("GET", "/u/x", [Key]))
.

%% ---------------------------------------------------------------------
%% Virtual hosts
%% ---------------------------------------------------------------------

virtual_hosts()
->
	Default = twbs_test_lib:tmp_dir(),
	Site = twbs_test_lib:tmp_dir(),
	_ = twbs_test_lib:write_file(Default, "index.html", <<"default">>),
	_ = twbs_test_lib:write_file(Site, "index.html", <<"site">>),
	Hosts = #{
		"API.test" => #{routes => [{"/", twbs_test_handler}], auth => [{"/private", ["secret"]}]},
		"*.site.test" => #{docroot => Site},
		"*.deep.site.test" => #{docroot => Default}},
	with(#{docroot => Default, routes => [], hosts => Hosts}, fun host_checks/0, []),
	?assertEqual({error, {unknown_host_option, "x", color}}, twbs:start(#{hosts => #{"x" => #{color => 1}}})),
	?assertEqual({error, {bad_host, "x", {bad_option, routes}}}, twbs:start(#{hosts => #{"x" => #{routes => bad}}}))
.

host_checks()
->
	%% The host's own routes, whatever the case or port.
	{200, _, Api} = host_get("api.test", "/x"),
	?assertMatch(#{<<"route">> := [<<"x">>]}, json(Api)),
	?assertMatch({200, _, _}, host_get("Api.Test:8099", "/x")),
	%% Its own auth; other hosts don't have it.
	?assertMatch({401, _, _}, host_get("api.test", "/private")),
	?assertMatch({404, _, _}, host_get("localhost", "/private")),
	%% A *. pattern fits any name under it, the longest one first, but not
	%% the bare name.
	?assertMatch({200, _, <<"site">>}, host_get("www.site.test", "/")),
	?assertMatch({200, _, <<"default">>}, host_get("a.deep.site.test", "/")),
	?assertMatch({200, _, <<"default">>}, host_get("site.test", "/")),
	?assertMatch({404, _, _}, host_get("other.test", "/x")),
	%% Routes are kept per host.
	ok = twbs:add_route("api.test", "/extra", twbs_demo),
	?assertEqual([{<<"/">>, twbs_test_handler}, {<<"/extra">>, twbs_demo}], twbs:routes("api.test")),
	?assertEqual([], twbs:routes()),
	?assertMatch({404, _, _}, host_get("localhost", "/extra")),
	ok = twbs:remove_route("api.test", "/extra"),
	%% /openapi.json describes the host's own handlers.
	{200, _, ApiSpec} = host_get("api.test", "/openapi.json"),
	?assertMatch(#{<<"/items">> := _}, maps:get(<<"paths">>, json(ApiSpec))),
	{200, _, DefaultSpec} = host_get("localhost", "/openapi.json"),
	?assertEqual(#{}, maps:get(<<"paths">>, json(DefaultSpec)))
.

host_get(Host, Path) -> req("GET", Path, [{"Host", Host}]).

%% ---------------------------------------------------------------------
%% file_cache
%% ---------------------------------------------------------------------

file_cache()
->
	Dir = twbs_test_lib:tmp_dir(),
	File = twbs_test_lib:write_file(Dir, "a.txt", <<"one">>),
	with(#{docroot => Dir, file_cache => 1000}, fun file_cache/1, [File]),
	with(#{docroot => Dir, file_cache => 0}, fun no_file_cache/1, [File]),
	?assertEqual({error, {bad_option, file_cache}}, twbs:start(#{file_cache => -1}))
.

file_cache(File)
->
	?assertMatch({200, _, <<"one">>}, req("GET", "/a.txt")),
	ok = file:write_file(File, <<"two!">>),
	%% Within the second the lookup, contents included, is trusted (a slow
	%% CI machine can take hundreds of milliseconds to write a file)...
	?assertMatch({200, _, <<"one">>}, req("GET", "/a.txt")),
	%% ...then the file is looked at again.
	timer:sleep(1100),
	?assertMatch({200, _, <<"two!">>}, req("GET", "/a.txt")),
	%% Missing files are remembered too, and reconfigure/1 forgets everything.
	%% A minute, so the 404 is still remembered however slow the write is.
	ok = twbs:reconfigure(#{file_cache => 60000}),
	?assertMatch({404, _, _}, req("GET", "/b.txt")),
	_ = twbs_test_lib:write_file(filename:dirname(File), "b.txt", <<"b">>),
	?assertMatch({404, _, _}, req("GET", "/b.txt")),
	ok = twbs:reconfigure(#{file_cache => 60000}),
	?assertMatch({200, _, <<"b">>}, req("GET", "/b.txt")),
	%% Ranges come from the cached contents.
	?assertMatch({206, _, <<"wo">>}, req("GET", "/a.txt", [{"Range", "bytes=1-2"}]))
.

no_file_cache(File)
->
	ok = file:write_file(File, <<"three">>),
	?assertMatch({200, _, <<"three">>}, req("GET", "/a.txt")),
	ok = file:write_file(File, <<"four">>),
	?assertMatch({200, _, <<"four">>}, req("GET", "/a.txt"))
.

%% ---------------------------------------------------------------------
%% Cache-Control for static files
%% ---------------------------------------------------------------------

cache_rules()
->
	Dir = twbs_test_lib:tmp_dir(),
	_ = [twbs_test_lib:write_file(Dir, Name, <<"x">>) || Name <- ["assets/app.css", "fonts/a.woff2", "page.html"]],
	Rules = [{"/assets/", 31536000}, {"*.WOFF2", "public, max-age=60, immutable"}],
	with(#{docroot => Dir, cache_control => Rules}, fun cache_checks/0, []),
	?assertEqual({error, {bad_option, cache_control}}, twbs:start(#{cache_control => [{"assets", 60}]})),
	?assertEqual({error, {bad_option, cache_control}}, twbs:start(#{cache_control => [{"/a/", -1}]})),
	?assertEqual({error, {bad_option, cache_control}}, twbs:start(#{cache_control => ["/a/"]}))
.

cache_checks()
->
	{200, Css, _} = req("GET", "/assets/app.css"),
	?assertEqual(<<"public, max-age=31536000">>, header("cache-control", Css)),
	?assertEqual(1, length([Name || {Name = <<"cache-control">>, _} <- Css])),
	{200, Font, _} = req("GET", "/fonts/a.woff2"),
	?assertEqual(<<"public, max-age=60, immutable">>, header("cache-control", Font)),
	{200, Page, _} = req("GET", "/page.html"),
	?assertEqual(<<"no-cache">>, header("cache-control", Page)),
	%% A 304 carries the rule too; a 404 doesn't.
	{304, Again, _} = req("GET", "/assets/app.css", [{"If-None-Match", header("etag", Css)}]),
	?assertEqual(<<"public, max-age=31536000">>, header("cache-control", Again)),
	{404, Missing, _} = req("GET", "/assets/gone.css"),
	?assertNotEqual(<<"public, max-age=31536000">>, header("cache-control", Missing))
.

%% ---------------------------------------------------------------------
%% Request ids and log formats
%% ---------------------------------------------------------------------

%% A client that isn't a trusted proxy can't choose its id.
untrusted_request_ids()
->
	{200, Given, _} = req("GET", "/t/x", [{"X-Request-Id", "trace-42"}]),
	?assertMatch(<<_:16/binary>>, header("x-request-id", Given)),
	?assertNotEqual(<<"trace-42">>, header("x-request-id", Given))
.

request_ids()
->
	{200, Given, Body} = req("GET", "/t/x", [{"X-Request-Id", "trace-42.a:b"}]),
	?assertEqual(<<"trace-42.a:b">>, header("x-request-id", Given)),
	?assertMatch(#{<<"route">> := [<<"x">>]}, json(Body)),
	%% A new one when there is none, or the one sent isn't sane.
	{200, New, _} = req("GET", "/t/x"),
	?assertMatch(<<_:16/binary>>, header("x-request-id", New)),
	{200, Odd, _} = req("GET", "/t/x", [{"X-Request-Id", "has space"}]),
	?assertNotEqual(<<"has space">>, header("x-request-id", Odd)),
	{200, Long, _} = req("GET", "/t/x", [{"X-Request-Id", lists:duplicate(129, $a)}]),
	?assertMatch(<<_:16/binary>>, header("x-request-id", Long)),
	%% Errors twbs answers itself carry one too.
	{404, Missing, _} = req("GET", "/nothing"),
	?assertMatch(<<_:16/binary>>, header("x-request-id", Missing)),
	{400, Bad, _} = raw(<<"GET / HTTP/1.1\r\n\r\n">>),
	?assertMatch(<<_:16/binary>>, header("x-request-id", Bad))
.

json_log()
->
	Log = filename:join(twbs_test_lib:tmp_dir(), "access.log"),
	with(#{log_format => json, access_log => Log, trusted_proxies => [{127, 0, 0, 1}]}, fun json_log/1, [Log]),
	?assertEqual({error, {bad_option, log_format}}, twbs:start(#{log_format => yaml}))
.

%% With access_log set, request lines stay off the console unless
%% console_requests is true; twbs's other messages always show there.
console_requests()
->
	Log = filename:join(twbs_test_lib:tmp_dir(), "access.log"),
	Cases = [
		{#{}, true},
		{#{access_log => Log}, false},
		{#{access_log => Log, console_requests => true}, true},
		{#{console_requests => false}, false}],
	[with(Opts, fun console_check/1, [Shows]) || {Opts, Shows} <- Cases],
	with(#{}, fun console_reconfigured/1, [Log]),
	?assertEqual({error, {bad_option, console_requests}}, twbs:start(#{console_requests => sometimes}))
.

console_check(Shows)
->
	?assertEqual(Shows, console_shows([twbs, access])),
	?assert(console_shows([twbs]))
.

console_reconfigured(Log)
->
	?assert(console_shows([twbs, access])),
	ok = twbs:reconfigure(#{access_log => Log}),
	?assertNot(console_shows([twbs, access])),
	ok = twbs:reconfigure(#{console_requests => true}),
	?assert(console_shows([twbs, access]))
.

%% Whether the console handler's filters let an event of Domain through.
console_shows(Domain)
->
	{ok, #{filters := Filters, filter_default := Default}} = logger:get_handler_config(twbs_console),
	Event = #{level => notice, msg => {string, "x"}, meta => #{domain => Domain}},
	passes(Filters, Event, Default)
.

passes([], _Event, Default) -> Default =:= log;
passes([{_Id, {Fun, Arg}} | Rest], Event, Default)
->
	case Fun(Event, Arg) of
		stop -> false;
		ignore -> passes(Rest, Event, Default);
		_Logged -> true
	end
.

json_log(Log)
->
	{200, _, _} = req("GET", "/t/x", [{"User-Agent", <<"eunit ", 255>>}, {"X-Request-Id", "json-1"}]),
	ok = logger_std_h:filesync(twbs_access_log),
	{ok, Text} = file:read_file(Log),
	Lines = [json:decode(Line) || Line <- binary:split(Text, <<"
">>, [global, trim_all])],
	[Entry] = [Line || Line = #{<<"request_id">> := <<"json-1">>} <- Lines],
	?assertMatch(#{
		<<"type">> := <<"access">>,
		<<"level">> := <<"notice">>,
		<<"method">> := <<"GET">>,
		<<"path">> := <<"/t/x">>,
		<<"status">> := 200,
		<<"client">> := <<"127.0.0.1">>,
		<<"agent">> := <<"eunit ÿ"/utf8>>}, Entry),
	?assertMatch(#{<<"time">> := <<_:4/binary, "-", _/binary>>, <<"ms">> := _, <<"bytes">> := _}, Entry)
.

%% ---------------------------------------------------------------------
%% Path parameters
%% ---------------------------------------------------------------------

param_options()
->
	Routes = [{"/r/:id/things", twbs_test_handler}, {"/q/:id", twbs_demo}, {"/q/me", twbs_test_handler}],
	#{routes => Routes, auth => [{"/r/:id/things/private", ["secret"]}]}
.

path_params()
->
	{200, _, Body} = req("GET", "/r/7/things/x/y"),
	?assertMatch(#{<<"bindings">> := #{<<"id">> := <<"7">>}, <<"route">> := [<<"x">>, <<"y">>]}, json(Body)),
	%% Decoded, like path_info.
	{200, _, Spaced} = req("GET", "/r/a%20b/things"),
	?assertMatch(#{<<"bindings">> := #{<<"id">> := <<"a b">>}, <<"route">> := []}, json(Spaced)),
	?assertMatch({404, _, _}, req("GET", "/r/7")),
	%% Of two routes as long, the one with more literal segments wins.
	{200, _, Me} = req("GET", "/q/me/z"),
	?assertMatch(#{<<"route">> := [<<"z">>], <<"bindings">> := #{}}, json(Me)),
	?assertMatch({200, _, <<"<!DOCTYPE", _/binary>>}, req("GET", "/q/somebody")),
	%% Auth prefixes take parameters too.
	?assertMatch({401, _, _}, req("GET", "/r/9/things/private")),
	?assertMatch({200, _, _}, req("GET", "/r/9/things/private", [?SECRET])),
	?assertMatch({200, _, _}, req("GET", "/r/9/things/public")),
	Listed = twbs:routes(),
	?assert(lists:member({<<"/r/:id/things">>, twbs_test_handler}, Listed)),
	%% /openapi.json writes the parameter as {id}.
	{200, _, Spec} = req("GET", "/openapi.json"),
	?assertMatch(#{<<"/r/{id}/things/items">> := _}, maps:get(<<"paths">>, json(Spec)))
.

%% ---------------------------------------------------------------------
%% Middleware: two layers of twbs_test_middleware, outer then inner
%% ---------------------------------------------------------------------

middleware_options()
->
	Dir = twbs_test_lib:tmp_dir(),
	_ = twbs_test_lib:write_file(Dir, "file.txt", <<"file">>),
	Layers = [{twbs_test_middleware, "outer"}, {twbs_test_middleware, "inner"}],
	#{middleware => Layers, auth => [{"/t/private", ["secret"]}], docroot => Dir}
.

middleware()
->
	%% Answers come back through the inner layer first, so outer's header ends up first.
	{200, Headers, _} = req("GET", "/t/x"),
	?assertEqual([<<"outer">>, <<"inner">>], layers(Headers)),
	%% A rewrite happens before routing...
	{200, _, Moved} = req("GET", "/old/y"),
	?assertMatch(#{<<"route">> := [<<"y">>]}, json(Moved)),
	%% ...and before auth, so it can't get round an auth prefix; the 401
	%% still comes back through both layers.
	{401, Denied, _} = req("GET", "/old/private"),
	?assertEqual([<<"outer">>, <<"inner">>], layers(Denied)),
	?assertMatch({200, _, _}, req("GET", "/old/private", [?SECRET])),
	%% The first layer stops it, so no layer sees the answer on its way out.
	{403, Blocked, _} = req("GET", "/t/x", [{"X-Block", "1"}]),
	?assertEqual(<<"outer">>, header("x-blocked-by", Blocked)),
	?assertEqual([], layers(Blocked)),
	%% Static files and 404s go through it too.
	{200, File, <<"file">>} = req("GET", "/file.txt"),
	?assertEqual([<<"outer">>, <<"inner">>], layers(File)),
	{404, Missing, _} = req("GET", "/nothing.txt"),
	?assertEqual([<<"outer">>, <<"inner">>], layers(Missing)),
	?assertMatch({500, _, _}, req("GET", "/t/x", [{"X-Crash", "1"}])),
	%% /healthz comes before the middleware.
	{200, Health, _} = req("GET", "/healthz"),
	?assertEqual([], layers(Health)),
	?assertEqual({error, {bad_middleware, lists}}, twbs:start(#{middleware => [lists]})),
	?assertEqual({error, {bad_middleware, no_such_module}}, twbs:start(#{middleware => [no_such_module]})),
	?assertEqual({error, {bad_option, middleware}}, twbs:start(#{middleware => [{"x", 1}]}))
.

layers(Headers) -> [Value || {<<"x-middleware">>, Value} <- Headers].

%% ---------------------------------------------------------------------
%% twbs_events
%% ---------------------------------------------------------------------

-define(WATCHED, [
	[twbs, request, start],
	[twbs, request, stop],
	[twbs, handler, exception],
	[twbs, connection, refused]]).

monitoring_events()
->
	ok = twbs_events:attach(test_events, ?WATCHED, fun ?MODULE:forward_event/4, self()),
	?assertEqual({error, already_exists}, twbs_events:attach(test_events, [], fun ?MODULE:forward_event/4, self())),
	try
		{200, _, _} = req("GET", "/t/x"),
		{[twbs, request, start], #{monotonic_time := _}, StartMeta} = next_event(),
		?assertMatch(#{method := 'GET', path := <<"/t/x">>}, StartMeta),
		{[twbs, request, stop], #{duration := Duration, response_bytes := Bytes}, Meta} = next_event(),
		?assert(Duration >= 0 andalso Bytes > 0),
		?assertMatch(#{status := 200, client := {127, 0, 0, 1}, scheme := http}, Meta),
		%% A handler that crashes: start, the exception, then the 500.
		{500, _, _} = req("GET", "/t/crash"),
		?assertMatch({[twbs, request, start], _, _}, next_event()),
		?assertMatch({[twbs, handler, exception], _, #{module := twbs_test_handler, reason := boom}}, next_event()),
		?assertMatch({[twbs, request, stop], _, #{status := 500}}, next_event())
	after
		ok = twbs_events:detach(test_events)
	end,
	?assertEqual({error, not_found}, twbs_events:detach(test_events)),
	%% A handler that crashes is detached, and requests go on.
	ok = twbs_events:attach(test_crash, [[twbs, request, stop]], fun ?MODULE:crash_event/4, none),
	?assertMatch({200, _, _}, req("GET", "/t/x")),
	timer:sleep(100),
	?assertNot(lists:keymember(test_crash, 1, twbs_events:handlers())),
	?assertMatch({200, _, _}, req("GET", "/t/x"))
.

refused_event()
->
	ok = twbs_events:attach(test_refused, [[twbs, connection, refused]], fun ?MODULE:forward_event/4, self()),
	try
		_First = kept_open(),
		_Second = kept_open(),
		Third = twbs_test_lib:open(),
		ok = twbs_test_lib:send_req(Third, "GET", "/t/x", []),
		{503, _, _} = twbs_test_lib:recv_response(Third),
		?assertMatch({[twbs, connection, refused], _, #{reason := max_client_connections}}, next_event())
	after
		ok = twbs_events:detach(test_refused)
	end
.

forward_event(Event, Measurements, Meta, Pid) -> Pid ! {event, Event, Measurements, Meta}.

crash_event(_Event, _Measurements, _Meta, _Config) -> error(on_purpose).

next_event()
->
	receive
		{event, Event, Measurements, Meta} -> {Event, Measurements, Meta}
	after 2000 -> timeout
	end
.

%% ---------------------------------------------------------------------
%% Certificate reload
%% ---------------------------------------------------------------------

certificates()
->
	{ok, _} = application:ensure_all_started(ssl),
	?assertEqual({error, not_running}, twbs:reload_certificates()),
	with(#{}, fun no_https/0),
	Live = twbs_test_lib:make_certs(twbs_test_lib:tmp_dir()),
	Renewed = twbs_test_lib:make_certs(twbs_test_lib:tmp_dir()),
	with(#{https => Live#{port => twbs_test_lib:tls_port()}}, fun reload/2, [Live, Renewed])
.

no_https() -> ?assertEqual({error, no_https}, twbs:reload_certificates()).

reload(Live = #{keyfile := KeyFile}, Renewed)
->
	First = server_cert(),
	replace_files(Live, Renewed),
	?assertEqual(First, server_cert()),
	?assertEqual(ok, twbs:reload_certificates()),
	Second = server_cert(),
	?assertNotEqual(First, Second),
	%% A broken key file is refused, and the old certificate stays.
	{ok, Key} = file:read_file(KeyFile),
	ok = file:write_file(KeyFile, <<"not a key">>),
	?assertEqual({error, {bad_certificate_file, KeyFile}}, twbs:reload_certificates()),
	ok = file:write_file(KeyFile, Key),
	%% The watcher: stamps that don't match the files make it reload.
	replace_files(Live, twbs_test_lib:make_certs(twbs_test_lib:tmp_dir())),
	twbs ! {check_certs, []},
	_ = sys:get_state(twbs),
	?assertNotEqual(Second, server_cert())
.

replace_files(Live, New)
->
	_ = [{ok, _} = file:copy(maps:get(Key, New), maps:get(Key, Live)) || Key <- [certfile, keyfile, cacertfile]],
	ok
.

server_cert()
->
	{ok, Sock} = ssl:connect("localhost", twbs_test_lib:tls_port(), [{verify, verify_none}, binary, {active, false}]),
	{ok, Der} = ssl:peercert(Sock),
	ok = ssl:close(Sock),
	Der
.

%% RFC 9846, E.5: TLS 1.2 only with forward secrecy (no static ECDH), no
%% CCM_8, and the server's order wins over the client's. Renegotiation is
%% refused. The test certificates are P-256, so TLS 1.2 uses ECDHE_ECDSA.
tls_settings()
->
	{ok, _} = application:ensure_all_started(ssl),
	Certs = twbs_test_lib:make_certs(twbs_test_lib:tmp_dir()),
	with(#{https => Certs#{port => twbs_test_lib:tls_port()}}, fun tls_checks/0)
.

tls_checks()
->
	Refused = [
		{'tlsv1.2', "TLS_ECDH_ECDSA_WITH_AES_128_GCM_SHA256"},
		{'tlsv1.2', "TLS_ECDHE_ECDSA_WITH_AES_128_CCM_8"},
		{'tlsv1.3', "TLS_AES_128_CCM_8_SHA256"}],
	[?assertMatch({error, _}, tls_connect(Version, [Suite])) || {Version, Suite} <- Refused],
	%% The client would rather have AES-128; the server's list puts AES-256 first.
	Preferred = ["TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256", "TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384"],
	{ok, Sock} = tls_connect('tlsv1.2', Preferred),
	{ok, [{selected_cipher_suite, Chosen}]} = ssl:connection_information(Sock, [selected_cipher_suite]),
	?assertMatch(#{key_exchange := ecdhe_ecdsa, cipher := aes_256_gcm}, Chosen),
	?assertMatch({error, _}, ssl:renegotiate(Sock)),
	ok = ssl:close(Sock),
	{ok, Tls13} = tls_connect('tlsv1.3', ["TLS_AES_128_GCM_SHA256"]),
	ok = ssl:close(Tls13)
.

tls_connect(Version, Suites)
->
	Opts = [{verify, verify_none}, {versions, [Version]}, {ciphers, [ssl:str_to_suite(Suite) || Suite <- Suites]}],
	ssl:connect("localhost", twbs_test_lib:tls_port(), [binary, {active, false} | Opts], 5000)
.

%% ---------------------------------------------------------------------
%% gzip for handler answers
%% ---------------------------------------------------------------------

gzip()
->
	{200, Headers, Body} = req("GET", "/t/big", [{"Accept-Encoding", "gzip, deflate"}]),
	?assertEqual(<<"gzip">>, header("content-encoding", Headers)),
	?assertEqual(<<"Accept-Encoding">>, header("vary", Headers)),
	?assertEqual(<<"W/\"v1\"">>, header("etag", Headers)),
	{200, PlainHeaders, Plain} = req("GET", "/t/big"),
	?assertEqual(Plain, zlib:gunzip(Body)),
	?assertEqual(undefined, header("content-encoding", PlainHeaders)),
	?assertEqual(<<"\"v1\"">>, header("etag", PlainHeaders)),
	%% Small answers aren't worth it.
	{200, SmallHeaders, _} = req("GET", "/t/x", [{"Accept-Encoding", "gzip"}]),
	?assertEqual(undefined, header("content-encoding", SmallHeaders))
.

no_gzip()
->
	{200, Headers, _} = req("GET", "/t/big", [{"Accept-Encoding", "gzip"}]),
	?assertEqual(undefined, header("content-encoding", Headers))
.

%% ---------------------------------------------------------------------
%% Streams and Server-Sent Events
%% ---------------------------------------------------------------------

streams()
->
	{200, Headers, Body} = req("GET", "/t/stream"),
	?assertEqual(<<"chunked">>, header("transfer-encoding", Headers)),
	?assertEqual(undefined, header("content-length", Headers)),
	?assertEqual(<<"4\r\none \r\n9\r\ntwo three\r\n0\r\n\r\n">>, Body),
	%% HTTP/1.0 has no chunks: the body ends with the connection.
	{200, OldHeaders, OldBody} = raw(<<"GET /t/stream HTTP/1.0\r\n\r\n">>),
	?assertEqual(undefined, header("transfer-encoding", OldHeaders)),
	?assertEqual(<<"one two three">>, OldBody),
	?assertMatch({200, _, <<>>}, req("HEAD", "/t/stream")),
	%% A producer that crashes cuts the body short: no closing chunk.
	{200, _, Cut} = req("GET", "/t/stream_crash"),
	?assertEqual(<<"7\r\npartial\r\n">>, Cut),
	%% The connection stays open for the next request.
	Two = <<"GET /t/stream HTTP/1.1\r\nHost: x\r\n\r\nGET /t/frame HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>,
	{200, _, Both} = raw(Two),
	?assertMatch({_, _}, binary:match(Both, <<"0\r\n\r\nHTTP/1.1 200 OK\r\n">>))
.

events()
->
	{200, Headers, Body} = req("GET", "/t/events"),
	?assertEqual(<<"text/event-stream">>, header("content-type", Headers)),
	?assertEqual(<<"no-store">>, header("cache-control", Headers)),
	Expected = <<": hello\n\ndata: plain\n\nid: 7\nevent: updatex\nretry: 500\ndata: a\ndata: b\n\n">>,
	?assertEqual(Expected, dechunk(Body))
.

%% /t/quiet sends one event, then waits: twbs sends a comment line every
%% 100 ms, and once the client has gone the producer hears
%% {twbs, stopping} while the server keeps running. With heartbeat =>
%% false nothing more comes.
sse_heartbeat()
->
	register(twbs_test_sse_watcher, self()),
	try
		Quiet = open_stream("/t/quiet", <<"data: started">>),
		_ = read_until(Quiet, <<": ping">>, <<>>),
		ok = gen_tcp:close(Quiet),
		?assertEqual(stopping, sse_ended()),
		?assertMatch({200, _, _}, req("GET", "/healthz")),
		Off = open_stream("/t/quiet_off", <<"data: started">>),
		?assertEqual({error, timeout}, gen_tcp:recv(Off, 0, 500)),
		ok = gen_tcp:close(Off)
	after
		unregister(twbs_test_sse_watcher)
	end,
	?assertError({bad_option, heartbeat}, twbs:sse(fun erlang:display/1, #{heartbeat => 0}))
.

sse_ended()
->
	receive
		{sse_ended, How} -> How
	after 3000 -> still_running
	end
.

%% Both kinds of producer end at once when the server stops, well inside
%% drain_timeout (3 s).
stopping_streams()
->
	{ok, _} = twbs:start(#{port => twbs_test_lib:port(), docroot => twbs_test_lib:tmp_dir(), routes => ?ROUTES}),
	Wait = open_stream("/t/wait", <<"waiting">>),
	Poll = open_stream("/t/poll", <<"polling">>),
	Started = erlang:monotonic_time(millisecond),
	ok = twbs:stop(),
	?assert(erlang:monotonic_time(millisecond) - Started < 2000),
	?assertMatch({_, _}, binary:match(read_closed(Wait, <<>>), <<"data: bye">>)),
	?assertMatch({_, _}, binary:match(read_closed(Poll, <<>>), <<"data: bye">>))
.

%% A socket whose stream has started: First has arrived.
open_stream(Path, First)
->
	Sock = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Sock, "GET", Path, []),
	_ = read_until(Sock, First, <<>>),
	Sock
.

read_until(Sock, Part, Acc)
->
	case binary:match(Acc, Part) of
		nomatch
		->
			{ok, Data} = gen_tcp:recv(Sock, 0, 5000),
			read_until(Sock, Part, <<Acc/binary, Data/binary>>);
		_ -> Acc
	end
.

read_closed(Sock, Acc)
->
	case gen_tcp:recv(Sock, 0, 5000) of
		{ok, Data} -> read_closed(Sock, <<Acc/binary, Data/binary>>);
		{error, _} -> Acc
	end
.

dechunk(Body)
->
	[SizeLine, Rest] = binary:split(Body, <<"\r\n">>),
	case binary_to_integer(SizeLine, 16) of
		0 -> <<>>;
		Size
		->
			<<Chunk:Size/binary, "\r\n", More/binary>> = Rest,
			<<Chunk/binary, (dechunk(More))/binary>>
	end
.

%% ---------------------------------------------------------------------
%% WebSockets (twbs_test_ws echoes; /t/ws allows 1000-byte messages)
%% ---------------------------------------------------------------------

websocket()
->
	{101, Headers, Sock} = ws_open("/t/ws", []),
	%% The example key and answer from RFC 6455.
	?assertEqual(<<"s3pPLMBiTxaQ9kYGzzhZRbK+xOo=">>, header("sec-websocket-accept", Headers)),
	?assertEqual(<<"Upgrade">>, header("connection", Headers)),
	?assertEqual({1, <<"hello">>}, ws_recv(Sock)),
	ok = ws_send(Sock, 1, <<"héllo"/utf8>>),
	?assertEqual({1, <<"héllo"/utf8>>}, ws_recv(Sock)),
	ok = ws_send(Sock, 2, <<0, 1, 2>>),
	?assertEqual({2, <<0, 1, 2>>}, ws_recv(Sock)),
	ok = ws_send(Sock, 9, <<"are you there">>),
	?assertEqual({10, <<"are you there">>}, ws_recv(Sock)),
	%% A message in two fragments, a ping between them.
	ok = gen_tcp:send(Sock, [<<0:1, 0:3, 2:4, 1:1, 2:7, 0:32>>, <<"ab">>]),
	ok = ws_send(Sock, 9, <<>>),
	ok = gen_tcp:send(Sock, [<<1:1, 0:3, 0:4, 1:1, 2:7, 0:32>>, <<"cd">>]),
	?assertEqual({10, <<>>}, ws_recv(Sock)),
	?assertEqual({2, <<"abcd">>}, ws_recv(Sock)),
	%% Other processes reach the client through handle_info/2.
	twbs_test_ws ! {say, <<"news">>},
	?assertEqual({1, <<"news">>}, ws_recv(Sock)),
	?assertEqual({2, <<"news">>}, ws_recv(Sock)),
	%% The client closes; the server answers with the same code.
	register(twbs_test_ws_watcher, self()),
	try
		ok = ws_send(Sock, 8, <<1000:16>>),
		?assertEqual({8, <<1000:16>>}, ws_recv(Sock)),
		?assertEqual(closed, ws_recv(Sock)),
		?assertEqual({remote, 1000}, terminated())
	after
		unregister(twbs_test_ws_watcher)
	end
.

terminated()
->
	receive
		{ws_terminated, Reason} -> Reason
	after 2000 -> timeout
	end
.

websocket_errors()
->
	?assertEqual(1000, close_code({frame, 1, <<"stop">>})),
	?assertEqual(1009, close_code({frame, 2, binary:copy(<<"x">>, 1001)})),
	%% Empty fragments count toward max_frame too, so they can't go on for
	%% ever: 100 of them pass 1000 bytes.
	Start = <<0:1, 0:3, 2:4, 1:1, 1:7, 0:32, "x">>,
	Empty = <<0:1, 0:3, 0:4, 1:1, 0:7, 0:32>>,
	?assertEqual(1009, close_code({raw, [Start, binary:copy(Empty, 100)]})),
	?assertEqual(1007, close_code({frame, 1, <<255, 254>>})),
	?assertEqual(1011, close_code({frame, 1, <<"crash">>})),
	%% Frames from a client must be masked.
	?assertEqual(1002, close_code({raw, <<1:1, 0:3, 1:4, 0:1, 2:7, "hi">>})),
	%% A continuation with no message to continue.
	?assertEqual(1002, close_code({raw, [<<1:1, 0:3, 0:4, 1:1, 1:7, 0:32>>, "x"]}))
.

%% The close code the server sends, on a new WebSocket, after a masked
%% frame or raw bytes.
close_code(Send)
->
	{101, _, Sock} = ws_open("/t/ws", []),
	{1, <<"hello">>} = ws_recv(Sock),
	ok = send(Sock, Send),
	{8, <<Code:16, _/binary>>} = ws_recv(Sock),
	ok = gen_tcp:close(Sock),
	Code
.

send(Sock, {frame, Op, Payload}) -> ws_send(Sock, Op, Payload);
send(Sock, {raw, Bytes}) -> gen_tcp:send(Sock, Bytes).

websocket_handshake()
->
	?assertMatch({403, _, _}, ws_open("/t/ws_origin", [{"Origin", "https://evil.test"}])),
	?assertMatch({101, _, _}, ws_open("/t/ws_origin", [{"Origin", "https://OK.test"}])),
	%% No Origin: not a browser.
	?assertMatch({101, _, _}, ws_open("/t/ws_origin", [])),
	{426, Headers, _} = ws_open("/t/ws", [{"Sec-WebSocket-Version", "8"}]),
	?assertEqual(<<"13">>, header("sec-websocket-version", Headers)),
	?assertMatch({400, _, _}, req("GET", "/t/ws")),
	?assertMatch({400, _, _}, ws_open("/t/ws", [{"Sec-WebSocket-Key", "short"}])),
	Head = [{"Connection", "Upgrade"}, {"Upgrade", "websocket"}, {"Sec-WebSocket-Version", "13"}],
	?assertMatch({400, _, _}, req("HEAD", "/t/ws", [{"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="} | Head]))
.

%% The test stops the server itself; if it fails before that, the server
%% is stopped anyway, so the tests after it don't all fail too.
websocket_stop()
->
	{ok, _} = twbs:start(#{port => twbs_test_lib:port(), docroot => twbs_test_lib:tmp_dir(), routes => ?ROUTES}),
	try
		{101, _, Sock} = ws_open("/t/ws", []),
		{1, <<"hello">>} = ws_recv(Sock),
		Stopper = spawn(twbs, stop, []),
		?assertMatch({8, <<1001:16, _/binary>>}, ws_recv(Sock)),
		ok = ws_send(Sock, 8, <<1001:16>>),
		?assertEqual(closed, ws_recv(Sock)),
		Ref = monitor(process, Stopper),
		receive
			{'DOWN', Ref, process, Stopper, _} -> ok
		after 5000 -> error(stop_timeout)
		end,
		?assertEqual(undefined, whereis(twbs))
	after
		stop_if_running()
	end
.

stop_if_running()
->
	case whereis(twbs) of
		undefined -> ok;
		_ -> twbs:stop()
	end
.

%% ---------------------------------------------------------------------
%% Uploads: bodies up to 1000 bytes in memory, up to 100000 in a file.
%% ---------------------------------------------------------------------

upload_options() -> #{limits => #{max_body => 1000, max_upload => 100000}, auth => [{"/t/upload", ["secret"]}]}.

uploads()
->
	Before = upload_files(),
	Big = binary:copy(<<"0123456789">>, 3000),
	Form = form([{<<"title">>, none, <<"Hello">>}, {<<"file">>, <<"a.bin">>, Big}]),
	{200, _, Small} = req("POST", "/t/upload", [?SECRET, ?FORM], form([{<<"f">>, <<"s.txt">>, <<"small">>}])),
	?assertMatch(
		#{<<"body_file">> := null, <<"parts">> := [#{<<"filename">> := <<"s.txt">>, <<"in_file">> := false}]},
		json(Small)),
	{200, _, Spooled} = req("POST", "/t/upload", [?SECRET, ?FORM], Form),
	#{<<"body_file">> := Size, <<"body_size">> := 0, <<"parts">> := [Title, File]} = json(Spooled),
	?assertEqual(byte_size(Form), Size),
	?assertMatch(#{<<"name">> := <<"title">>, <<"head">> := <<"Hello">>, <<"in_file">> := false}, Title),
	?assertMatch(#{<<"filename">> := <<"a.bin">>, <<"size">> := 30000, <<"in_file">> := true}, File),
	?assertMatch(#{<<"type">> := <<"application/octet-stream">>}, File),
	?assertMatch({413, _, _}, req("POST", "/t/upload", [?SECRET, ?FORM], binary:copy(<<"x">>, 100001))),
	?assertMatch({401, _, _}, req("POST", "/t/upload", [?FORM], Form)),
	?assertMatch({413, _, _}, req("POST", "/index.html", [?FORM], Form)),
	Short = [?SECRET, ?FORM, {"Content-Length", "20000"}],
	{200, _, Cut} = req("POST", "/t/upload", Short, binary:part(Form, 0, 20000)),
	?assertMatch(#{<<"parts">> := <<"incomplete">>}, json(Cut)),
	%% Form data in a body_file is validated too.
	BigForm = form([{<<"title">>, none, <<"Big">>}, {<<"file">>, <<"b.bin">>, Big}]),
	{200, _, Checked} = req("POST", "/t/forms", [?FORM], BigForm),
	?assertMatch(#{<<"form">> := #{<<"title">> := <<"Big">>, <<"file">> := <<"b.bin">>}}, json(Checked)),
	?assertMatch(#{<<"parts">> := 2}, json(Checked)),
	%% Expect: 100-continue: the 401 comes before the body is sent.
	Sock = twbs_test_lib:open(),
	Head = [{"Expect", "100-continue"}, ?FORM, {"Content-Length", integer_to_list(byte_size(Form))}],
	ok = twbs_test_lib:send_req(Sock, "POST", "/t/upload", Head),
	?assertMatch({401, _, _}, twbs_test_lib:recv_response(Sock)),
	ok = gen_tcp:close(Sock),
	%% Every file was removed after its answer.
	?assertEqual(Before, upload_files())
.

%% Files named upload_* that nobody touched for over an hour are removed
%% at start; newer ones, and other files, stay.
upload_dir()
->
	Dir = twbs_test_lib:tmp_dir(),
	Old = erlang:system_time(second) - 7200,
	[Stale, StalePart, Other] = [old_file(Dir, Name, Old) || Name <- ["upload_1", "upload_1.part1", "keep.txt"]],
	Fresh = twbs_test_lib:write_file(Dir, "upload_2", <<"new">>),
	with(maps:put(upload_dir, Dir, upload_options()), fun upload_dir/5, [Dir, Stale, StalePart, Other, Fresh]),
	?assertEqual({error, {bad_option, upload_dir}}, twbs:start(#{upload_dir => 42}))
.

upload_dir(Dir, Stale, StalePart, Other, Fresh)
->
	_ = sys:get_state(twbs),
	?assertEqual([false, false, true, true], [filelib:is_regular(File) || File <- [Stale, StalePart, Other, Fresh]]),
	Form = form([{<<"file">>, <<"a.bin">>, binary:copy(<<"x">>, 5000)}]),
	{200, _, Body} = req("POST", "/t/upload", [?SECRET, ?FORM], Form),
	#{<<"body_dir">> := Used} = json(Body),
	?assertEqual(string:lowercase(unicode:characters_to_binary(Dir)), string:lowercase(Used))
.

old_file(Dir, Name, Time)
->
	File = twbs_test_lib:write_file(Dir, Name, <<"old">>),
	ok = file:change_time(File, calendar:system_time_to_local_time(Time, second)),
	File
.

upload_files() -> lists:sort(filelib:wildcard(filename:join(twbs_router:default_upload_dir(), "*"))).

multipart()
->
	Type = <<"multipart/form-data; boundary=\"a b\"">>,
	Body = <<"preamble\r\n--a b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\n1\r\n--a b  \r\n",
		"Content-Disposition: form-data; name=\"y\"; filename=\"y.txt\"\r\nContent-Type: text/csv\r\n\r\n",
		"a,b\r\n\r\n--a b--\r\nepilogue">>,
	{ok, [X, Y]} = twbs_multipart:parse(Type, Body),
	?assertMatch(#{name := <<"x">>, content_type := <<"text/plain">>, body := <<"1">>}, X),
	?assertEqual(false, maps:is_key(filename, X)),
	?assertMatch(#{name := <<"y">>, filename := <<"y.txt">>, content_type := <<"text/csv">>, body := <<"a,b\r\n">>}, Y),
	?assertEqual({ok, []}, twbs_multipart:parse(<<"multipart/form-data; boundary=q">>, <<"--q--\r\n">>)),
	?assertEqual({error, incomplete}, twbs_multipart:parse(Type, binary:part(Body, 0, 60))),
	?assertEqual({error, not_multipart}, twbs_multipart:parse(<<"text/plain">>, Body)),
	?assertEqual({error, not_multipart}, twbs_multipart:parse(<<"multipart/form-data">>, Body)),
	Req = #{headers => [{<<"content-type">>, Type}], body => Body},
	?assertMatch({ok, [_, _]}, twbs_multipart:parse(Req))
.

%% The file is read 65536 bytes at a time; the delimiter after the file
%% part starts 3 bytes before the end of the first read.
multipart_file()
->
	Head = <<"--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"f.bin\"\r\n\r\n">>,
	Data = crypto:strong_rand_bytes(65536 - 3 - byte_size(Head)),
	Body = <<Head/binary, Data/binary, "\r\n--B\r\nContent-Disposition: form-data; name=\"n\"\r\n\r\nv\r\n--B--\r\n">>,
	File = twbs_test_lib:write_file(twbs_test_lib:tmp_dir(), "body", Body),
	Req = #{headers => [{<<"content-type">>, <<"multipart/form-data; boundary=B">>}], body => <<>>, body_file => File},
	{ok, [F, N]} = twbs_multipart:parse(Req),
	#{body := {file, PartFile, Size}} = F,
	?assertEqual(byte_size(Data), Size),
	?assertEqual({ok, Data}, file:read_file(PartFile)),
	?assertMatch(#{name := <<"n">>, body := <<"v">>}, N),
	%% Cut short: the part files made so far are removed.
	ok = file:delete(PartFile),
	ok = file:write_file(File, binary:part(Body, 0, byte_size(Body) - 10)),
	?assertEqual({error, incomplete}, twbs_multipart:parse(Req)),
	?assertEqual(false, filelib:is_regular(PartFile))
.

%% ---------------------------------------------------------------------
%% Answers against the handler's OpenAPI description
%% ---------------------------------------------------------------------

response_checks()
->
	Json = [{"Content-Type", "application/json"}],
	?assertEqual(ok, check({200, Json, <<"{\"ok\":true}">>})),
	?assertMatch({mismatch, [#{in := body}]}, check({200, Json, <<"{\"ok\":\"yes\"}">>})),
	?assertMatch({mismatch, [#{in := body}]}, check({200, Json, <<"{\"ok\":">>})),
	?assertMatch({mismatch, [#{in := header}]}, check({200, [{"Content-Type", "text/plain"}], <<"ok">>})),
	?assertEqual(ok, check({404, Json, <<"{}">>})),
	?assertMatch({mismatch, [#{in := status}]}, check({500, Json, <<"{}">>})),
	?assertEqual(ok, check({200, [], {stream, fun twbs:send_chunk/2}})),
	%% Paths and methods the description doesn't list aren't checked.
	Unlisted = #{method => 'GET', path_info => [<<"nope">>]},
	?assertEqual(ok, twbs_validate:response(twbs_test_handler, Unlisted, {500, [], <<>>}))
.

check(Response)
->
	twbs_validate:response(twbs_test_handler, #{method => 'GET', path_info => [<<"answers">>, <<"a">>]}, Response)
.

response_logged()
->
	ok = twbs_test_lib:capture_logs(),
	try
		?assertMatch({200, _, <<"{\"ok\":true}">>}, req("GET", "/t/answers/good")),
		%% Answered as the handler meant it, and logged.
		?assertMatch({200, _, <<"{\"ok\":\"yes\"}">>}, req("GET", "/t/answers/bad")),
		?assertMatch({warning, _}, twbs_test_lib:logged(<<"/t/answers/bad with 200">>, 2000)),
		?assertMatch({503, _, _}, req("GET", "/t/answers/down")),
		?assertMatch({warning, _}, twbs_test_lib:logged(<<"/t/answers/down with 503">>, 2000)),
		?assertEqual(timeout, twbs_test_lib:logged(<<"/t/answers/good">>, 200))
	after
		twbs_test_lib:stop_capture()
	end
.
