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
		?assertMatch({200, _, _}, req("GET", "/demo/time")),
		%% Every option is read from the environment: a bad value is noticed.
		[?assertEqual({error, {bad_option, Key}}, reload_with(Key, bad)) || Key <- [file_cache, csp, hsts, compress]],
		?assertEqual(ok, reload_with(file_cache, 0))
	after
		ok = application:stop(twbs),
		ok = application:unload(twbs)
	end,
	?assertEqual(undefined, whereis(twbs_sup))
.

%% twbs_app:reload() with one more setting, which is taken out again after.
reload_with(Key, Value)
->
	ok = application:set_env(twbs, Key, Value),
	Result = twbs_app:reload(),
	ok = application:unset_env(twbs, Key),
	Result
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

%% Run from a release, relative file names are taken from the release's
%% root folder (a Windows service starts in ERTS's bin folder); absolute
%% names and other values stay as they are.
anchor_paths_test()
->
	Env = #{
		access_log => "log/access.log",
		users_file => "data/users.dets",
		upload_dir => "uploads",
		docroot => filename:absname("www"),
		https => #{port => 8443, certfile => "certs/cert.pem", keyfile => filename:absname("key.pem")},
		port => 8080},
	Root = filename:absname("release"),
	Anchored = twbs_app:anchor_paths(Env, Root),
	?assertEqual(filename:join(Root, "log/access.log"), maps:get(access_log, Anchored)),
	?assertEqual(filename:join(Root, "data/users.dets"), maps:get(users_file, Anchored)),
	?assertEqual(filename:join(Root, "uploads"), maps:get(upload_dir, Anchored)),
	?assertEqual(filename:absname("www"), maps:get(docroot, Anchored)),
	Https = #{
		port => 8443,
		certfile => filename:join(Root, "certs/cert.pem"),
		keyfile => filename:absname("key.pem")},
	?assertEqual(Https, maps:get(https, Anchored)),
	?assertEqual(8080, maps:get(port, Anchored)),
	?assertEqual(#{access_log => false}, twbs_app:anchor_paths(#{access_log => false}, Root))
.

%% Token files too, in auth and in a virtual host's auth, with the
%% virtual host's docroot.
anchor_token_files_test()
->
	Absolute = filename:absname("other_tokens"),
	Env = #{
		auth => [
			{"/api", [{env, "TWBS_API_TOKENS"}, {file, "data/api_tokens"}, "inline"]},
			{"/admin", {file, Absolute}},
			{"/old", {env, "ADMIN_TOKENS"}}],
		hosts => #{"api.example.com" => #{docroot => "sites/api", auth => [{"/", {file, "data/host_tokens"}}]}}},
	Root = filename:absname("release"),
	Anchored = twbs_app:anchor_paths(Env, Root),
	Auth = [
		{"/api", [{env, "TWBS_API_TOKENS"}, {file, filename:join(Root, "data/api_tokens")}, "inline"]},
		{"/admin", {file, Absolute}},
		{"/old", {env, "ADMIN_TOKENS"}}],
	?assertEqual(Auth, maps:get(auth, Anchored)),
	Host = #{
		docroot => filename:join(Root, "sites/api"),
		auth => [{"/", {file, filename:join(Root, "data/host_tokens")}}]},
	?assertEqual(#{"api.example.com" => Host}, maps:get(hosts, Anchored))
.
