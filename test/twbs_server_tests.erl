-module(twbs_server_tests).

%% The server process itself: options, code reloads, sys, stopping with
%% open connections, connection limits and request deadlines.

-include_lib("eunit/include/eunit.hrl").

-import(twbs_test_lib, [req/2]).

-define(PORT, 8099).

%% Started by stop_async/0 through ?MODULE.
-export([stop_and_report/1]).

%% ---------------------------------------------------------------------
%% Options are checked before anything starts
%% ---------------------------------------------------------------------

options_test()
->
	?assertEqual({error, {unknown_option, prot}}, twbs:start(#{prot => 1})),
	?assertEqual({error, no_listeners}, twbs:start(#{port => false})),
	?assertEqual({error, redirect_needs_https}, twbs:start(#{redirect => true})),
	?assertEqual({error, {bad_option, validate}}, twbs:start(#{validate => yes})),
	?assertEqual({error, {bad_option, max_connections}}, twbs:start(#{max_connections => 0})),
	?assertEqual({error, {bad_option, ip}}, twbs:start(#{ip => {1, 2, 3}})),
	?assertEqual({error, {bad_option, cors}}, twbs:start(#{cors => #{origins => "http://x"}})),
	?assertEqual({error, {bad_auth_tokens, "/api"}}, twbs:start(#{auth => [{"/api", nope}]})),
	?assertEqual({error, {no_handle_function, lists}}, twbs:start(#{routes => [{"/x", lists}]})),
	?assertEqual({error, {unknown_limit, max_bdy}}, twbs:start(#{limits => #{max_bdy => 1}})),
	?assertEqual({error, {bad_limit, max_body}}, twbs:start(#{limits => #{max_body => 0}})),
	?assertEqual({error, {bad_option, hsts}}, twbs:start(#{hsts => yes})),
	BadPolicies = [yes, "", " ", "default-src 'self'\r\nX: y", [8217], {report_only, ""}, {report, "img-src *"}],
	[?assertEqual({error, {bad_option, csp}}, twbs:start(#{csp => Policy})) || Policy <- BadPolicies],
	%% A value of one of the other two isn't good enough.
	BadIsolation = [{coop, true}, {coop, require_corp}, {coep, same_origin}, {corp, "same-origin"}],
	[?assertEqual({error, {bad_option, Key}}, twbs:start(#{Key => Value})) || {Key, Value} <- BadIsolation],
	BadPermissions = [
		yes,
		"",
		"camera",
		"camera 'none'",
		"camera=none",
		"camera=(),",
		"camera=(); microphone=()",
		"camera=(); microphone=self",
		"camera=(https://a.test)",
		"camera=()\r\nX: y"],
	BadPermission = {error, {bad_option, permissions_policy}},
	[?assertEqual({Policy, BadPermission}, {Policy, twbs:start(#{permissions_policy => Policy})})
		|| Policy <- BadPermissions],
	Missing = #{certfile => "nope.pem", keyfile => "nope.pem"},
	?assertMatch({error, {file_not_found, certfile, _}}, twbs:start(#{https => Missing})),
	?assertEqual(undefined, whereis(twbs))
.

%% Tokens can come from an environment variable, read at start.
env_tokens_test()
->
	true = os:putenv("TWBS_TEST_TOKENS", "one, two"),
	{ok, _} = twbs:start(#{port => ?PORT, auth => [{"/", {env, "TWBS_TEST_TOKENS"}}]}),
	try
		?assertMatch({401, _, _}, req("GET", "/")),
		?assertMatch({404, _, _}, twbs_test_lib:req("GET", "/x", [{"Authorization", "Bearer two"}]))
	after
		ok = twbs:stop(),
		os:unsetenv("TWBS_TEST_TOKENS")
	end
.

%% Tokens can come from a file, one per line, read at start and again on
%% reconfigure. A missing file gives none; a list mixes sources.
file_tokens_test()
->
	Dir = twbs_test_lib:tmp_dir(),
	File = twbs_test_lib:write_file(Dir, "tokens", <<16#EF, 16#BB, 16#BF, "# not a token\r\n\r\n  one  \r\ntwo\n">>),
	?assertMatch({error, {auth_tokens_file, Dir, _}}, twbs:start(#{auth => [{"/", {file, Dir}}]})),
	?assertEqual({error, {bad_auth_tokens, "/"}}, twbs:start(#{auth => [{"/", [{file, 42}]}]})),
	Auth = [{"/", [{file, File}, {file, filename:join(Dir, "missing")}, "inline"]}],
	{ok, _} = twbs:start(#{port => ?PORT, auth => Auth}),
	try
		?assertEqual(401, status_with_token("")),
		?assertEqual(404, status_with_token("one")),
		?assertEqual(404, status_with_token("two")),
		?assertEqual(404, status_with_token("inline")),
		?assertEqual(401, status_with_token("# not a token")),
		_ = twbs_test_lib:write_file(Dir, "tokens", <<"three\n">>),
		ok = twbs:reconfigure(#{auth => Auth}),
		?assertEqual(404, status_with_token("three")),
		?assertEqual(401, status_with_token("one")),
		%% What Windows PowerShell's "four" > tokens writes.
		Utf16 = unicode:characters_to_binary("four\r\n", utf8, {utf16, little}),
		_ = twbs_test_lib:write_file(Dir, "tokens", [<<16#FF, 16#FE>>, Utf16]),
		ok = twbs:reconfigure(#{auth => Auth}),
		?assertEqual(404, status_with_token("four")),
		?assertEqual(401, status_with_token("three"))
	after
		ok = twbs:stop()
	end
.

status_with_token(Token)
->
	{Status, _, _} = twbs_test_lib:req("GET", "/x", [{"Authorization", "Bearer " ++ Token}]),
	Status
.

%% Listening on loopback (the default) is not reachable from another
%% address of this machine, but ip => any is.
loopback_test()
->
	{ok, _} = twbs:start(#{port => ?PORT}),
	try
		{ok, Sock} = gen_tcp:connect({127, 0, 0, 1}, ?PORT, []),
		gen_tcp:close(Sock),
		case non_loopback_address() of
			none -> ok;
			Ip -> ?assertMatch({error, _}, gen_tcp:connect(Ip, ?PORT, [], 1000))
		end
	after
		ok = twbs:stop()
	end
.

non_loopback_address()
->
	{ok, Interfaces} = inet:getifaddrs(),
	Addresses = [Ip || {_Name, Props} <- Interfaces, {addr, Ip = {A, _, _, _}} <- Props, A =/= 127],
	case Addresses of
		[Ip | _] -> Ip;
		[] -> none
	end
.

%% ---------------------------------------------------------------------
%% A running server
%% ---------------------------------------------------------------------

server_test_() -> {setup, fun setup/0, fun cleanup/1, fun tests/1}.

setup()
->
	Dir = twbs_test_lib:tmp_dir(),
	{ok, _} = users_api:start(#{file => filename:join(Dir, "users.dets")}),
	ok
.

cleanup(ok)
->
	_ = twbs:stop(),
	ok = users_api:stop()
.

tests(ok)
->
	[
		{"survives two code reloads", ?_test(reloads())},
		{"answers sys messages", ?_test(sys_messages())},
		{"stop closes open connections", ?_test(stop_closes())},
		{"proc_lib:stop works too", ?_test(proc_lib_stop())},
		{"connection limit", ?_test(limit())},
		{"a pool of acceptors per socket", ?_test(acceptor_pool())},
		{"dead connections don't use up the limit", ?_test(dead_connections())},
		{timeout, 30, {"headers trickled too slowly get 408", ?_test(slow_headers())}}
	]
.

reloads()
->
	{ok, Server} = twbs:start(#{port => ?PORT, routes => [{"/api/users", users_api}]}),
	Store = whereis(users_api),
	reload_server(), reload(users_api), timer:sleep(200),
	reload_server(), reload(users_api), timer:sleep(500),
	?assertEqual(Server, whereis(twbs)),
	?assertEqual(Store, whereis(users_api)),
	?assertMatch({200, _, _}, req("GET", "/api/users")),
	ok = twbs:stop()
.

%% The server, its acceptors and its connections run in these modules;
%% the second reload purges the first one's code, killing what still runs
%% in it.
reload_server() -> _ = [reload(Module) || Module <- [twbs, twbs_acceptor, twbs_conn]], ok.

reload(Module)
->
	_ = code:purge(Module),
	{module, Module} = code:load_file(Module)
.

sys_messages()
->
	{ok, _} = twbs:start(#{port => ?PORT, auth => [{"/private", ["secret"]}]}),
	try
		%% One listener per address: IPv4, plus IPv6 where the machine has it.
		?assertMatch({state, [_ | _], 3000, [], #{}, #{}}, sys:get_state(twbs)),
		?assertEqual(users_api, sys:get_state(users_api)),
		ok = sys:suspend(twbs),
		?assertMatch({404, _, _}, req("GET", "/nope")),
		ok = sys:resume(twbs),
		?assertEqual([], twbs:routes()),
		%% format_status/1 keeps the token hashes out of status and crash reports.
		Hash = crypto:hash(sha256, <<"secret">>),
		?assertEqual(nomatch, binary:match(term_to_binary(sys:get_status(twbs)), Hash))
	after
		ok = twbs:stop()
	end
.

%% A start that fails in init returns the error, without taking the
%% linked caller down. Linux and macOS refuse to bind a port that earlier
%% tests' connections still hold in TIME_WAIT unless reuseaddr is set.
%% Windows doesn't need it, and there it means sharing the port.
failed_start_test()
->
	Reuse = case os:type() of
		{win32, _} -> [];
		_ -> [{reuseaddr, true}]
	end,
	{ok, Blocker} = gen_tcp:listen(?PORT, [{ip, loopback} | Reuse]),
	try
		?assertMatch({error, {listen_failed, ?PORT, _}}, twbs:start_link(#{port => ?PORT})),
		?assertEqual(undefined, whereis(twbs)),
		?assert(is_process_alive(self()))
	after
		gen_tcp:close(Blocker)
	end
.

%% While twbs listens on every address, nobody can take over the port on
%% one of them (Windows would allow that without exclusiveaddruse). macOS
%% still lets a program of the same user do it, so there the test only
%% makes sure the socket it got is closed again.
port_not_shared_test()
->
	{ok, _} = twbs:start(#{port => ?PORT, ip => any}),
	try
		case {os:type(), gen_tcp:listen(?PORT, [{ip, loopback}, {reuseaddr, true}])} of
			{_, {error, _}} -> ok;
			{{unix, darwin}, {ok, Taken}} -> gen_tcp:close(Taken);
			{_, {ok, Taken}}
			->
				gen_tcp:close(Taken),
				error(port_taken_over)
		end
	after
		ok = twbs:stop()
	end
.

already_running_test()
->
	{ok, _} = twbs:start(#{port => ?PORT}),
	try
		?assertEqual({error, {already_running, twbs}}, twbs:start(#{port => ?PORT + 1}))
	after
		ok = twbs:stop()
	end,
	?assertEqual({error, not_running}, twbs:stop())
.

stop_closes()
->
	{ok, _} = twbs:start(#{port => ?PORT}),
	Sock = kept_alive(),
	ok = twbs:stop(),
	?assertMatch({error, _}, twbs_test_lib:recv_response(send_again(Sock)))
.

proc_lib_stop()
->
	{ok, _} = twbs:start(#{port => ?PORT}),
	Sock = kept_alive(),
	ok = proc_lib:stop(twbs),
	?assertMatch({error, _}, twbs_test_lib:recv_response(send_again(Sock))),
	?assertEqual(undefined, whereis(twbs))
.

kept_alive()
->
	Sock = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Sock, "GET", "/nope", []),
	{404, _, _} = twbs_test_lib:recv_response(Sock),
	Sock
.

send_again(Sock)
->
	timer:sleep(100),
	_ = twbs_test_lib:send_req(Sock, "GET", "/nope", []),
	Sock
.

%% Each listen socket gets its own acceptors; one that dies is replaced,
%% and many clients connecting at once are all served.
acceptor_pool()
->
	?assertEqual({error, {bad_option, acceptors}}, twbs:start(#{port => ?PORT, acceptors => 0})),
	{ok, _} = twbs:start(#{port => ?PORT, acceptors => 3}),
	try
		{state, [{http, ?PORT, _, Acceptors, _} | _], _, _, _, _} = sys:get_state(twbs),
		?assertEqual(3, length(Acceptors)),
		[Victim | Others] = Acceptors,
		exit(Victim, kill),
		timer:sleep(100),
		{state, [{http, ?PORT, _, Now, _} | _], _, _, _, _} = sys:get_state(twbs),
		?assertEqual(3, length(Now)),
		?assertNot(lists:member(Victim, Now)),
		?assertEqual([], Others -- Now),
		_ = [twbs_test_lib:async(pool, "GET", "/nope", [], <<>>) || _ <- lists:seq(1, 50)],
		?assertEqual(lists:duplicate(50, 404), [twbs_test_lib:await(pool, 5000) || _ <- lists:seq(1, 50)])
	after
		ok = twbs:stop()
	end
.

limit()
->
	{ok, _} = twbs:start(#{port => ?PORT, max_connections => 2}),
	A = twbs_test_lib:open(),
	B = twbs_test_lib:open(),
	timer:sleep(100),
	{503, Headers, _} = req("GET", "/"),
	?assertEqual(<<"1">>, twbs_test_lib:header("retry-after", Headers)),
	gen_tcp:close(A),
	timer:sleep(100),
	?assertMatch({404, _, _}, req("GET", "/nope")),
	gen_tcp:close(B),
	ok = twbs:stop()
.

dead_connections()
->
	{ok, _} = twbs:start(#{port => ?PORT, max_connections => 1}),
	_Doomed = kept_alive(),
	reload_server(), timer:sleep(200), reload_server(), timer:sleep(500),
	?assertMatch({404, _, _}, req("GET", "/nope")),
	ok = twbs:stop()
.

slow_headers()
->
	{ok, _} = twbs:start(#{port => ?PORT}),
	Sock = twbs_test_lib:open(),
	ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: x\r\n">>),
	Started = erlang:monotonic_time(millisecond),
	{ok, Response} = trickle(Sock, 1),
	Seconds = (erlang:monotonic_time(millisecond) - Started) div 1000,
	?assertMatch(<<"HTTP/1.1 408", _/binary>>, Response),
	?assert(Seconds >= 9 andalso Seconds =< 12),
	gen_tcp:close(Sock),
	ok = twbs:stop()
.

%% One header a second; between headers, look for the server's answer.
trickle(_Sock, 20) -> {error, no_response};
trickle(Sock, N)
->
	case gen_tcp:recv(Sock, 0, 1000) of
		{ok, Data} -> {ok, Data};
		{error, timeout}
		->
			_ = gen_tcp:send(Sock, [<<"X-Slow: ">>, integer_to_binary(N), <<"\r\n">>]),
			trickle(Sock, N + 1);
		Error -> Error
	end
.

%% A request in progress when stop/0 comes finishes; an idle kept-alive
%% connection is closed straight away.
drain_test()
->
	{ok, _} = twbs:start(#{port => ?PORT, routes => [{"/t", twbs_test_handler}]}),
	Idle = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Idle, "GET", "/nope", []),
	{404, _, _} = twbs_test_lib:recv_response(Idle),
	_ = twbs_test_lib:async(slow, "GET", "/t/slow", [], <<>>),
	wait_for_connections(1, 1, 500),
	Started = erlang:monotonic_time(millisecond),
	ok = twbs:stop(),
	Took = erlang:monotonic_time(millisecond) - Started,
	?assertEqual(200, twbs_test_lib:await(slow, 5000)),
	?assert(Took >= 500 andalso Took < 3000),
	?assertMatch({error, _}, gen_tcp:recv(Idle, 0, 1000))
.

%% drain_timeout caps the wait: a request that takes longer is cut off.
drain_timeout_test()
->
	{ok, _} = twbs:start(#{port => ?PORT, routes => [{"/t", twbs_test_handler}], limits => #{drain_timeout => 200}}),
	_ = twbs_test_lib:async(slow, "GET", "/t/slow", [], <<>>),
	wait_for_connections(1, 0, 500),
	Started = erlang:monotonic_time(millisecond),
	ok = twbs:stop(),
	?assert(erlang:monotonic_time(millisecond) - Started < 700),
	?assertEqual(closed, twbs_test_lib:await(slow, 5000))
.

%% A connection opened just before stop/0, whose request comes after it,
%% is waited for like a busy one: its request is answered, with
%% Connection: close, before stop/0 returns. The kept-alive one being
%% closed shows that stop/0 has begun.
drain_new_test()
->
	{ok, _} = twbs:start(#{port => ?PORT, routes => [{"/t", twbs_test_handler}]}),
	Idle = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Idle, "GET", "/nope", []),
	{404, _, _} = twbs_test_lib:recv_response(Idle),
	Sock = twbs_test_lib:open(),
	wait_for_count(2, 500),
	Stopper = stop_async(),
	?assertEqual({error, closed}, gen_tcp:recv(Idle, 0, 3000)),
	ok = twbs_test_lib:send_req(Sock, "GET", "/t/csp", []),
	{Status, Headers, Body} = twbs_test_lib:recv_response(Sock),
	?assertEqual({200, <<"ok">>}, {Status, Body}),
	?assertEqual(<<"close">>, twbs_test_lib:header("connection", Headers)),
	?assertMatch({stopped, _}, stopped(Stopper))
.

%% One that sends nothing (a browser's preconnect, say) holds stop/0 up for
%% a second at most, not the whole drain_timeout, and is then closed.
drain_silent_test()
->
	{ok, _} = twbs:start(#{port => ?PORT, routes => [{"/t", twbs_test_handler}], limits => #{drain_timeout => 5000}}),
	Sock = twbs_test_lib:open(),
	wait_for_count(1, 500),
	Stopper = stop_async(),
	{stopped, Took} = stopped(Stopper),
	?assert(Took < 2000),
	?assertMatch({error, _}, gen_tcp:recv(Sock, 0, 1000))
.

%% twbs:stop/0 from a process of its own, which reports how long it took.
stop_async() -> spawn_link(?MODULE, stop_and_report, [self()]).

stop_and_report(Parent)
->
	Started = erlang:monotonic_time(millisecond),
	ok = twbs:stop(),
	Parent ! {self(), stopped, erlang:monotonic_time(millisecond) - Started}
.

stopped(Stopper)
->
	receive
		{Stopper, stopped, Took} -> {stopped, Took}
	after 6000 -> timeout
	end
.

%% Waits until the server has Count connections, whatever their state.
wait_for_count(Count, 0) -> error({connections, Count, ets:tab2list(twbs_connections)});
wait_for_count(Count, Tries)
->
	case ets:info(twbs_connections, size) of
		Count -> ok;
		_
		->
			timer:sleep(10),
			wait_for_count(Count, Tries - 1)
	end
.

%% Waits, 10 ms at a time, until the server has Busy connections working
%% on a request and Idle ones waiting for one, so that stop/0 comes in the
%% middle of the slow request. A fixed pause wasn't enough: on a busy
%% machine the client hadn't connected yet, stop/0 closed the port first,
%% and the client crashed with econnrefused. A kept-alive connection is
%% still busy for a moment after its answer, hence the count of idle ones.
wait_for_connections(Busy, Idle, 0) -> error({connections, Busy, Idle, ets:tab2list(twbs_connections)});
wait_for_connections(Busy, Idle, Tries)
->
	Now = [{length(ets:match_object(twbs_connections, {'_', State, '_'})), State} || State <- [busy, idle]],
	case Now of
		[{Busy, busy}, {Idle, idle}] -> ok;
		_
		->
			timer:sleep(10),
			wait_for_connections(Busy, Idle, Tries - 1)
	end
.

%% With loopback (the default), IPv6's ::1 answers too where the machine
%% has IPv6.
ipv6_test()
->
	{ok, _} = twbs:start(#{port => ?PORT}),
	try
		{state, Listeners, _, _, _, _} = sys:get_state(twbs),
		case length(Listeners) of
			2
			->
				{ok, Sock} = gen_tcp:connect({0, 0, 0, 0, 0, 0, 0, 1}, ?PORT, [inet6, binary, {active, false}]),
				ok = gen_tcp:send(Sock, <<"GET / HTTP/1.1\r\nHost: [::1]\r\nConnection: close\r\n\r\n">>),
				{ok, <<"HTTP/1.1 200", _/binary>>} = gen_tcp:recv(Sock, 0, 3000),
				gen_tcp:close(Sock);
			1 -> ok
		end
	after
		ok = twbs:stop()
	end
.

%% A handler that takes too long gets 504, and its worker is gone; the
%% connection and the server carry on.
handler_timeout_test()
->
	{ok, _} = twbs:start(#{port => ?PORT, routes => [{"/t", twbs_test_handler}], limits => #{handler_timeout => 300}}),
	try
		Before = length(processes()),
		Started = erlang:monotonic_time(millisecond),
		?assertMatch({504, _, _}, req("GET", "/t/hang")),
		?assert(erlang:monotonic_time(millisecond) - Started < 2000),
		timer:sleep(100),
		?assert(length(processes()) =< Before),
		?assertMatch({200, _, <<"ok">>}, req("GET", "/t/frame"))
	after
		ok = twbs:stop()
	end
.

%% Hidden files are not served; .well-known is.
hidden_files_test()
->
	Www = twbs_test_lib:tmp_dir(),
	twbs_test_lib:write_file(Www, ".env", <<"SECRET=1">>),
	twbs_test_lib:write_file(Www, ".git/config", <<"[core]">>),
	twbs_test_lib:write_file(Www, ".well-known/security.txt", <<"Contact: x">>),
	{ok, _} = twbs:start(#{port => ?PORT, docroot => Www}),
	try
		?assertMatch({403, _, _}, req("GET", "/.env")),
		?assertMatch({403, _, _}, req("GET", "/.git/config")),
		?assertMatch({403, _, _}, req("GET", "/%2Eenv")),
		?assertMatch({200, _, <<"Contact: x">>}, req("GET", "/.well-known/security.txt"))
	after
		ok = twbs:stop()
	end
.

%% A link inside www (a junction on Windows, where symbolic links need
%% extra rights) must not lead out of it.
links_test()
->
	Dir = twbs_test_lib:tmp_dir(),
	Www = filename:join(Dir, "www"),
	twbs_test_lib:write_file(Www, "plain.txt", <<"plain">>),
	twbs_test_lib:write_file(Dir, "outside/secret.txt", <<"secret">>),
	Link = filename:join(Www, "linked"),
	ok = make_dir_link(filename:join(Dir, "outside"), Link),
	{ok, _} = twbs:start(#{port => ?PORT, docroot => Www}),
	try
		?assertMatch({200, _, <<"plain">>}, req("GET", "/plain.txt")),
		?assertMatch({403, _, _}, req("GET", "/linked/secret.txt")),
		?assertMatch({403, _, _}, req("GET", "/linked/"))
	after
		ok = twbs:stop(),
		%% Remove the link itself (not what it points to) before anything
		%% deletes the folder: file:del_dir_r would follow it.
		ok = remove_link(Link)
	end
.

remove_link(Link)
->
	case os:type() of
		{win32, _} -> file:del_dir(Link);
		_ -> file:delete(Link)
	end
.

make_dir_link(Target, Link)
->
	case os:type() of
		{win32, _}
		->
			_ = os:cmd(["mklink /J \"", filename:nativename(Link), "\" \"", filename:nativename(Target), "\""]),
			case file:read_link_info(Link) of
				{ok, _} -> ok;
				Error -> Error
			end;
		_ -> file:make_symlink(Target, Link)
	end
.

%% A response finished while the server stops says Connection: close.
close_while_stopping_test()
->
	{ok, _} = twbs:start(#{port => ?PORT, routes => [{"/t", twbs_test_handler}]}),
	Sock = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Sock, "GET", "/t/slow", []),
	timer:sleep(300),
	_ = spawn(twbs, stop, []),
	{200, Headers, <<"slow">>} = twbs_test_lib:recv_response(Sock),
	?assertEqual(<<"close">>, twbs_test_lib:header("connection", Headers)),
	gen_tcp:close(Sock),
	timer:sleep(500),
	?assertEqual(undefined, whereis(twbs))
.
