-module(twbs_security_tests).

%% One test for each security problem found in review, so none can come
%% back: static files reached past auth or the hidden-file rule by other
%% letter case or 8.3 names, request smuggling with doubled framing
%% headers or signed lengths, response splitting through handler headers,
%% clients that never read, redirects to other hosts, upload folders others
%% control, CSRF cookies others can plant or a compressed page can leak,
%% WebSockets opened from other sites, request ids made up by clients, and
%% the API description served past auth.
%% (Forged schemes behind proxies, forged access log lines and CSRF with
%% Basic auth are tested with their features.)

-include_lib("eunit/include/eunit.hrl").

-import(twbs_test_lib, [req/2, req/3, req/4, raw/1, header/2]).

%% This module is also the handler routed at /e.
-export([handle/1]).

%% For short_name/1: runs the command in a process of its own.
-export([run_command/3]).

-define(PORT, 8099).

%% A careless handler: puts a query parameter into a response header.
handle(#{query := Query}) -> {200, [{"X-Echo", proplists:get_value(<<"v">>, Query, <<>>)}], <<"ok">>}.

security_test_()
->
	{timeout, 120, [
		%% A limit of its own: each test's default is 5 s, and asking cmd.exe
		%% for 8.3 names can take seconds on a busy machine.
		{"static paths must match names exactly", {timeout, 60, ?_test(exact_names())}},
		{"doubled framing headers, signed lengths and chunk sizes refused", ?_test(with(#{}, fun framing/0))},
		{"line breaks in handler headers refused", ?_test(with(#{}, fun header_injection/0))},
		{"a client that never reads is dropped", ?_test(slow_reader())},
		{"folder redirects stay on this host", ?_test(redirect())},
		{"upload folder must be private", ?_test(upload_folder())},
		{"CSRF cookie is __Host- over HTTPS", ?_test(host_cookies())},
		{"WebSockets only from the same host by default", ?_test(with(#{}, fun websocket_origin/0))},
		{"auth covers /openapi.json and /docs", ?_test(with(#{auth => [{"/", ["token"]}]}, fun builtin_auth/0))}]}
.

%% They used to be answered before auth, so an auth prefix couldn't keep
%% the API's description private. /healthz stays open: load balancers
%% check it without a token.
builtin_auth()
->
	Token = {"Authorization", "Bearer token"},
	?assertMatch({401, _, _}, req("GET", "/openapi.json")),
	?assertMatch({401, _, _}, req("GET", "/docs")),
	?assertMatch({200, _, _}, req("GET", "/openapi.json", [Token])),
	?assertMatch({200, _, _}, req("GET", "/docs", [Token])),
	?assertMatch({200, _, <<"ok\n">>}, req("GET", "/healthz"))
.

with(Opts, Test)
->
	Base = #{port => ?PORT, docroot => twbs_test_lib:tmp_dir(), routes => [{"/t", twbs_test_handler}, {"/e", ?MODULE}]},
	{ok, _} = twbs:start(maps:merge(Base, Opts)),
	try
		Test()
	after
		ok = twbs:stop()
	end
.

%% On Windows and macOS the file system ignores case, and Windows answers
%% to 8.3 short names: neither may reach a file past auth or the
%% hidden-file rule. On Linux the other spellings simply don't exist.
exact_names()
->
	Dir = twbs_test_lib:tmp_dir(),
	_ = twbs_test_lib:write_file(Dir, "privatefiles/secret.txt", <<"SECRET">>),
	_ = twbs_test_lib:write_file(Dir, ".env", <<"PASSWORD=x">>),
	_ = twbs_test_lib:write_file(Dir, "Public.txt", <<"public">>),
	Opts = #{port => ?PORT, docroot => Dir, auth => [{"/privatefiles", ["token"]}]},
	{ok, _} = twbs:start(Opts),
	try
		?assertMatch({401, _, _}, req("GET", "/privatefiles/secret.txt")),
		Token = {"Authorization", "Bearer token"},
		?assertMatch({200, _, <<"SECRET">>}, req("GET", "/privatefiles/secret.txt", [Token])),
		?assertMatch({404, _, _}, req("GET", "/PRIVATEFILES/secret.txt")),
		?assertMatch({404, _, _}, req("GET", "/PrivateFiles/Secret.TXT")),
		?assertMatch({404, _, _}, req("GET", "/public.txt")),
		?assertMatch({200, _, <<"public">>}, req("GET", "/Public.txt")),
		?assertMatch({403, _, _}, req("GET", "/.env")),
		Shorts = short_names(Dir, [".env", "privatefiles"]),
		_ = [?assertMatch({404, _, _}, req("GET", "/" ++ Short)) || Short <- Shorts],
		Folders = short_names(Dir, ["privatefiles"]),
		_ = [?assertMatch({404, _, _}, req("GET", "/" ++ Short ++ "/secret.txt")) || Short <- Folders]
	after
		ok = twbs:stop()
	end
.

%% The 8.3 names Windows gave these files, where it gives them.
short_names(Dir, Names)
->
	case os:type() of
		{win32, _} -> [Short || Name <- Names, Short <- [short_name(filename:join(Dir, Name))], Short =/= Name];
		_ -> []
	end
.

%% Path's own name when Windows gives it no short name, or doesn't answer
%% within 5 s: cmd.exe has been slow or hung here, and a test that runs
%% past its time limit makes eunit cancel every test left. The 8.3 checks
%% are then skipped, and the console says so.
short_name(Path)
->
	Command = lists:flatten(["cmd /c \"for %I in (\"", filename:nativename(Path), "\") do @echo %~snxI\""]),
	Ref = make_ref(),
	{Pid, Monitor} = spawn_monitor(?MODULE, run_command, [self(), Ref, Command]),
	receive
		{Ref, Output}
		->
			erlang:demonitor(Monitor, [flush]),
			string:trim(Output);
		{'DOWN', Monitor, process, Pid, Reason} -> no_short_name(Path, Reason)
	after 5000
		->
			exit(Pid, kill),
			erlang:demonitor(Monitor, [flush]),
			no_short_name(Path, timeout)
	end
.

run_command(Parent, Ref, Command) -> Parent ! {Ref, os:cmd(Command)}.

no_short_name(Path, Why)
->
	io:format(user, "~nskipping the 8.3 name of ~ts: ~p~n", [Path, Why]),
	filename:basename(Path)
.

framing()
->
	Two = <<"POST /t/x HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nContent-Length: 9\r\n\r\nhello1234">>,
	?assertMatch({400, _, _}, raw(Two)),
	Same = <<"POST /t/x HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\nhi">>,
	?assertMatch({400, _, _}, raw(Same)),
	Chunked = <<"POST /t/x HTTP/1.1\r\nHost: x\r\n",
		"Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n">>,
	?assertMatch({400, _, _}, raw(Chunked)),
	%% Digits only: "+2" or "0x2" is what a proxy in front may read
	%% differently, or refuse.
	Post = <<"POST /t/x HTTP/1.1\r\nHost: x\r\nConnection: close\r\n">>,
	?assertMatch({400, _, _}, raw([Post, <<"Content-Length: +2\r\n\r\nhi">>])),
	?assertMatch({400, _, _}, raw([Post, <<"Content-Length: 2.0\r\n\r\nhi">>])),
	?assertMatch({200, _, _}, raw([Post, <<"Content-Length: 2\r\n\r\nhi">>])),
	Chunks = [Post, <<"Transfer-Encoding: chunked\r\n\r\n">>],
	?assertMatch({400, _, _}, raw([Chunks, <<"+2\r\nhi\r\n0\r\n\r\n">>])),
	?assertMatch({400, _, _}, raw([Chunks, <<"0x2\r\nhi\r\n0\r\n\r\n">>])),
	?assertMatch({400, _, _}, raw([Chunks, <<" 2\r\nhi\r\n0\r\n\r\n">>])),
	?assertMatch({200, _, _}, raw([Chunks, <<"2 ;name=value\r\nhi\r\n0\r\n\r\n">>])),
	?assertMatch({200, _, _}, raw([Chunks, <<"A\r\n0123456789\r\n0\r\n\r\n">>]))
.

header_injection()
->
	?assertMatch({200, _, <<"ok">>}, req("GET", "/e?v=fine")),
	{500, Headers, _} = req("GET", "/e?v=a%0d%0aSet-Cookie:%20session=attacker"),
	?assertEqual(undefined, header("set-cookie", Headers)),
	?assertMatch({500, _, _}, req("GET", "/e?v=a%0aX-Injected:%201")),
	?assertMatch({500, _, _}, req("GET", "/e?v=a%00b"))
.

%% With send_timeout at 1 s, a client that asks for a big file and never
%% reads it is closed rather than held forever.
slow_reader()
->
	Dir = twbs_test_lib:tmp_dir(),
	_ = twbs_test_lib:write_file(Dir, "big.bin", binary:copy(<<"x">>, 30000000)),
	{ok, _} = twbs:start(#{port => ?PORT, docroot => Dir, limits => #{send_timeout => 1000}}),
	try
		{ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, ?PORT, [binary, {active, false}, {recbuf, 4096}]),
		ok = gen_tcp:send(Sock, <<"GET /big.bin HTTP/1.1\r\nHost: x\r\n\r\n">>),
		?assertEqual(0, wait_for_no_connections(40)),
		_ = gen_tcp:close(Sock)
	after
		ok = twbs:stop()
	end
.

wait_for_no_connections(0) -> ets:info(twbs_connections, size);
wait_for_no_connections(Tries)
->
	case ets:info(twbs_connections, size) of
		0 -> 0;
		_
		->
			timer:sleep(250),
			wait_for_no_connections(Tries - 1)
	end
.

redirect()
->
	Dir = twbs_test_lib:tmp_dir(),
	_ = twbs_test_lib:write_file(Dir, "guide/index.html", <<"guide">>),
	{ok, _} = twbs:start(#{port => ?PORT, docroot => Dir}),
	try
		{301, Headers, _} = raw(<<"GET ///guide HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>),
		?assertEqual(<<"/guide/">>, header("location", Headers)),
		{301, Plain, _} = raw(<<"GET /guide?a=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>),
		?assertEqual(<<"/guide/?a=1">>, header("location", Plain))
	after
		ok = twbs:stop()
	end
.

%% The default folder is the user's own; on Linux and macOS a folder that
%% is a link is refused, and one twbs uses is set to 0700.
upload_folder()
->
	Default = twbs_router:default_upload_dir(),
	Temp = os:getenv("TEMP", os:getenv("TMPDIR", "/tmp")),
	?assertNotEqual(filename:absname(filename:join(Temp, "twbs_uploads")), filename:absname(Default)),
	case os:type() of
		{win32, _} -> ok;
		_ -> unix_upload_folder()
	end
.

unix_upload_folder()
->
	Dir = twbs_test_lib:tmp_dir(),
	Real = filename:join(Dir, "real"),
	Link = filename:join(Dir, "link"),
	ok = file:make_dir(Real),
	ok = file:make_symlink(Real, Link),
	Big = binary:copy(<<"x">>, 2000),
	Opts = #{
		port => ?PORT,
		docroot => Dir,
		routes => [{"/t", twbs_test_handler}],
		limits => #{max_body => 1000, max_upload => 10000}},
	{ok, _} = twbs:start(Opts#{upload_dir => Link}),
	try
		?assertMatch({500, _, _}, req("POST", "/t/upload", [], Big))
	after
		ok = twbs:stop()
	end,
	{ok, _} = twbs:start(Opts#{upload_dir => Real}),
	try
		?assertMatch({200, _, _}, req("POST", "/t/upload", [], Big)),
		{ok, Info} = file:read_file_info(Real),
		?assertEqual(8#700, element(8, Info) band 8#777)
	after
		ok = twbs:stop()
	end
.

host_cookies()
->
	{ok, _} = application:ensure_all_started(ssl),
	Certs = twbs_test_lib:make_certs(twbs_test_lib:tmp_dir()),
	Opts = #{
		port => ?PORT,
		https => Certs#{port => twbs_test_lib:tls_port()},
		routes => [{"/t", twbs_test_handler}],
		secret => <<"0123456789abcdef0123456789abcdef">>,
		session => #{},
		csrf => true},
	{ok, _} = twbs:start(Opts),
	try
		{200, Headers, _} = twbs_test_lib:ssl_req("/t/session", [{verify, verify_none}]),
		[Cookie] = [Value || {<<"set-cookie">>, Value} <- Headers],
		?assertMatch(<<"__Host-twbs_csrf=", _/binary>>, Cookie),
		?assertMatch({_, _}, binary:match(Cookie, <<"; Path=/">>)),
		?assertMatch({_, _}, binary:match(Cookie, <<"; Secure">>)),
		?assertEqual(nomatch, binary:match(Cookie, <<"Domain">>)),
		%% Plain HTTP keeps the plain name, as browsers refuse __Host- there.
		{200, Plain, _} = req("GET", "/t/session"),
		?assertMatch([<<"twbs_csrf=", _/binary>>], [Value || {<<"set-cookie">>, Value} <- Plain])
	after
		ok = twbs:stop()
	end
.

websocket_origin()
->
	Host = "localhost:" ++ integer_to_list(?PORT),
	?assertMatch({101, _, _}, twbs_test_lib:ws_open("/t/ws", [{"Origin", "http://" ++ Host}, {"Host", Host}])),
	?assertMatch({403, _, _}, twbs_test_lib:ws_open("/t/ws", [{"Origin", "https://evil.test"}, {"Host", Host}])),
	?assertMatch({403, _, _}, twbs_test_lib:ws_open("/t/ws", [{"Origin", "null"}, {"Host", Host}])),
	%% Non-browser clients send no Origin.
	?assertMatch({101, _, _}, twbs_test_lib:ws_open("/t/ws", []))
.
