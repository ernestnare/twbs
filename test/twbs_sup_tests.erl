-module(twbs_sup_tests).

%% The supervisor, the OTP application, persistence of users_api's data,
%% and HTTPS.

-include_lib("eunit/include/eunit.hrl").

-import(twbs_test_lib, [req/2, req/3, req/4]).

-define(PORT, 8099).
-define(JSON, {"Content-Type", "application/json"}).

supervisor_test()
->
	Dir = twbs_test_lib:tmp_dir(),
	{ok, _} = twbs_sup:start(#{port => ?PORT, users_file => filename:join(Dir, "users.dets")}),
	try
		?assertMatch({201, _, _}, req("POST", "/api/users", [?JSON], <<"{\"name\":\"Ada\"}">>)),
		Twbs = whereis(twbs),
		exit(Twbs, kill),
		timer:sleep(300),
		?assertNotEqual(Twbs, whereis(twbs)),
		?assertEqual([{<<"/api/users">>, users_api}, {<<"/demo">>, twbs_demo}], twbs:routes()),
		Store = whereis(users_api),
		exit(Store, kill),
		timer:sleep(300),
		?assertNotEqual(Store, whereis(users_api)),
		{200, _, Users} = req("GET", "/api/users"),
		?assertMatch([#{<<"name">> := <<"Ada">>}], json:decode(Users)),
		ok = twbs:stop(),
		timer:sleep(200),
		?assertEqual(undefined, whereis(twbs))
	after
		ok = twbs_sup:stop()
	end
.

%% The data file keeps users and ids across a stop and a start.
persistence_test()
->
	File = filename:join(twbs_test_lib:tmp_dir(), "users.dets"),
	{ok, _} = users_api:start(#{file => File}),
	{ok, _} = twbs:start(#{port => ?PORT, routes => [{"/api/users", users_api}]}),
	try
		{201, _, _} = req("POST", "/api/users", [?JSON], <<"{\"name\":\"Ada\"}">>),
		ok = users_api:stop(),
		?assertMatch({503, _, _}, req("GET", "/api/users")),
		{ok, _} = users_api:start(#{file => File}),
		{200, _, Users} = req("GET", "/api/users"),
		?assertMatch([#{<<"id">> := 1, <<"name">> := <<"Ada">>}], json:decode(Users)),
		{201, _, Grace} = req("POST", "/api/users", [?JSON], <<"{\"name\":\"Grace\"}">>),
		?assertMatch(#{<<"id">> := 2}, json:decode(Grace))
	after
		_ = twbs:stop(),
		_ = users_api:stop()
	end
.

application_test()
->
	Dir = twbs_test_lib:tmp_dir(),
	ok = application:load(twbs),
	Settings = [
		{port, ?PORT},
		{users_file, filename:join(Dir, "users.dets")},
		{access_log, filename:join(Dir, "access.log")},
		{auth, [{"/api", ["app-token"]}]}],
	[ok = application:set_env(twbs, Key, Value) || {Key, Value} <- Settings],
	{ok, _} = application:ensure_all_started(twbs),
	try
		?assertMatch({401, _, _}, req("GET", "/api/users")),
		?assertMatch({200, _, _}, req("GET", "/api/users", [{"Authorization", "Bearer app-token"}])),
		?assertMatch({200, _, _}, req("GET", "/demo/time"))
	after
		ok = application:stop(twbs),
		ok = application:unload(twbs)
	end,
	?assertEqual(undefined, whereis(twbs_sup))
.

https_test()
->
	Certs = twbs_test_lib:make_certs(twbs_test_lib:tmp_dir()),
	Https = Certs#{port => twbs_test_lib:tls_port()},
	Opts = #{port => ?PORT, https => Https, redirect => true, hsts => 600, routes => [{"/demo", twbs_demo}]},
	{ok, _} = twbs:start(Opts),
	try
		{301, Headers, _} = req("GET", "/demo/time?x=1"),
		?assertEqual(<<"https://localhost:8499/demo/time?x=1">>, twbs_test_lib:header("location", Headers)),
		{200, TlsHeaders, Body} = twbs_test_lib:ssl_req("/demo/time", [{verify, verify_none}]),
		?assertEqual(<<"application/json">>, twbs_test_lib:header("content-type", TlsHeaders)),
		?assertEqual(<<"max-age=600">>, twbs_test_lib:header("strict-transport-security", TlsHeaders)),
		?assertEqual(undefined, twbs_test_lib:header("strict-transport-security", Headers)),
		?assertMatch(#{<<"utc">> := _}, json:decode(Body)),
		{200, _, Index} = twbs_test_lib:ssl_req("/", [{verify, verify_none}]),
		?assertNotEqual(nomatch, binary:match(Index, <<"It works">>))
	after
		ok = twbs:stop()
	end
.
