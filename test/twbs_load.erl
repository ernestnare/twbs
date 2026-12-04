-module(twbs_load).

%% Load and soak tests for twbs. Not an EUnit suite, so rebar3 eunit leaves
%% them out: they take a while, and their numbers depend on the machine.
%% They run on the code compiled for the tests (rebar3 as test compile):
%%
%%   erl +Q 65536 -noshell -pa _build/test/lib/twbs/ebin -pa _build/test/lib/twbs/test -eval "twbs_load:run(), halt()"
%%   ... -eval "twbs_load:run(#{clients => 200, seconds => 20}), halt()"
%%   ... -eval "twbs_load:soak(#{minutes => 30}), halt()"
%%
%% run/0,1 starts a server on port 8099 and measures, one scenario after
%% another: requests per second, latency (50th, 99th and 99.9th
%% percentile), errors and bytes per second. The clients run in the same
%% VM as the server, on the same machine, so they share its CPU: the
%% numbers are a floor, and good for comparing one version of twbs with
%% the next.
%%
%% The clients' sockets are Erlang ports in the same VM as the server's,
%% so holding many idle connections takes twice as many ports as a real
%% server would: start erl with +Q 65536 for more than about 4000.
%%
%% soak/1 runs mixed traffic for a long time, sampling memory, processes
%% and ports, and checks that once the traffic stops they come back to
%% where they started (no connection, process or table leaks).

-export([run/0, run/1, soak/1]).

%% Started by spawn, through ?MODULE.
-export([client/4, holder/3, mixer/4]).

-define(PORT, 8099).
-define(LOOPBACK, {127, 0, 0, 1}).

%% ---------------------------------------------------------------------
%% Benchmarks
%% ---------------------------------------------------------------------

-spec run() -> ok.
run() -> run(#{}).

%% Options: clients (default 50), seconds per scenario (default 5),
%% idle (connections held open at once, default 5000; 0 skips it),
%% access_log (also write the access log to a file, default false),
%% file_cache (passed to the server, default 1000), only (the names of the
%% scenarios to run, default all).
-spec run(map()) -> ok.
run(Opts0)
->
	Opts = maps:merge(#{clients => 50, seconds => 5, idle => 5000, access_log => false}, Opts0),
	Dir = docroot(),
	ok = start(Dir, Opts),
	try
		io:format("~ntwbs load test: ~B clients, ~B s per scenario, OTP ~s, ~B schedulers~n~n",
			[maps:get(clients, Opts), maps:get(seconds, Opts), erlang:system_info(otp_release),
				erlang:system_info(schedulers_online)]),
		io:format("~-28s ~10s ~10s ~8s ~8s ~8s ~7s ~10s~n",
			["scenario", "requests", "req/s", "p50 ms", "p99 ms", "p99.9", "errors", "MB/s"]),
		Only = maps:get(only, Opts, all),
		Chosen = [Scenario || Scenario = {Name, _, _} <- scenarios(), Only =:= all orelse lists:member(Name, Only)],
		_ = [report(Name, scenario(Request, Mode, Opts)) || {Name, Request, Mode} <- Chosen],
		_ = [report("websocket echo", websocket(Opts)) || Only =:= all orelse lists:member("websocket echo", Only)],
		_ = [idle(maps:get(idle, Opts)) || maps:get(idle, Opts) > 0],
		ok
	after
		stop()
	end
.

scenarios()
->
	[
		{"static 100 B, keep-alive", get("/small.txt", []), keep_alive},
		{"handler JSON, keep-alive", get("/t/x", []), keep_alive},
		{"handler gzip 4 KB", get("/t/big", [{"Accept-Encoding", "gzip"}]), keep_alive},
		{"static 1 MB, keep-alive", get("/large.bin", []), keep_alive},
		{"static 100 B, new connection", get("/small.txt", [{"Connection", "close"}]), connect_each},
		{"404, keep-alive", get("/missing.txt", []), keep_alive}]
.

get(Path, Headers)
->
	Lines = [[Name, ": ", Value, "\r\n"] || {Name, Value} <- [{"Host", "localhost"} | Headers]],
	iolist_to_binary(["GET ", Path, " HTTP/1.1\r\n", Lines, "\r\n"])
.

%% Clients send Request in a loop for the given time; each returns
%% {Count, Errors, Bytes, Latencies in microseconds}.
scenario(Request, Mode, #{clients := Clients, seconds := Seconds})
->
	Size = response_size(Request),
	Deadline = erlang:monotonic_time(millisecond) + Seconds * 1000,
	Pids = [spawn_monitor(?MODULE, client, [self(), {Request, Size}, Mode, Deadline]) || _ <- lists:seq(1, Clients)],
	Results = [collect(Pid, Ref) || {Pid, Ref} <- Pids],
	{Seconds, Results}
.

collect(Pid, Ref)
->
	receive
		{Pid, Result}
		->
			erlang:demonitor(Ref, [flush]),
			Result;
		{'DOWN', Ref, process, Pid, Reason} -> {0, 1, 0, [], Reason}
	end
.

%% Every answer to the same request is the same size (the date and the
%% request id have fixed widths), so one response tells how many bytes to
%% read for each of the rest.
response_size(Request)
->
	{ok, Sock} = connect(),
	ok = gen_tcp:send(Sock, Request),
	Response = read_response(Sock, <<>>),
	ok = gen_tcp:close(Sock),
	byte_size(Response)
.

read_response(Sock, Acc)
->
	case binary:split(Acc, <<"\r\n\r\n">>) of
		[Head, Body]
		->
			{match, [Length]} = re:run(Head, "Content-Length: (\\d+)", [{capture, all_but_first, binary}, caseless]),
			Missing = binary_to_integer(Length) - byte_size(Body),
			case Missing > 0 of
				true
				->
					{ok, Rest} = gen_tcp:recv(Sock, Missing, 10000),
					<<Acc/binary, Rest/binary>>;
				false -> Acc
			end;
		[_]
		->
			{ok, Data} = gen_tcp:recv(Sock, 0, 10000),
			read_response(Sock, <<Acc/binary, Data/binary>>)
	end
.

client(Parent, Work, keep_alive, Deadline)
->
	{ok, Sock} = connect(),
	Result = keep_alive(Sock, Work, Deadline, {0, 0, 0, []}),
	_ = gen_tcp:close(Sock),
	Parent ! {self(), Result}
;
client(Parent, Work, connect_each, Deadline) -> Parent ! {self(), connect_each(Work, Deadline, {0, 0, 0, []})};
client(Parent, websocket, keep_alive_ws, Deadline)
->
	{101, _, Sock} = twbs_test_lib:ws_open("/t/ws", []),
	{1, <<"hello">>} = twbs_test_lib:ws_recv(Sock),
	Result = echo(Sock, Deadline, {0, 0, 0, []}),
	_ = gen_tcp:close(Sock),
	Parent ! {self(), Result}
.

echo(Sock, Deadline, Acc = {Count, Errors, Bytes, Times})
->
	Payload = <<"0123456789abcdef0123456789abcdef">>,
	case erlang:monotonic_time(millisecond) < Deadline of
		false -> Acc;
		true
		->
			Started = erlang:monotonic_time(microsecond),
			ok = twbs_test_lib:ws_send(Sock, 1, Payload),
			case twbs_test_lib:ws_recv(Sock) of
				{1, Payload} -> echo(Sock, Deadline, {Count + 1, Errors, Bytes + 34, [elapsed(Started) | Times]});
				_ -> {Count, Errors + 1, Bytes, Times}
			end
	end
.

keep_alive(Sock, Work = {Request, Size}, Deadline, Acc = {Count, Errors, Bytes, Times})
->
	case erlang:monotonic_time(millisecond) < Deadline of
		false -> Acc;
		true
		->
			Started = erlang:monotonic_time(microsecond),
			case exchange(Sock, Request, Size) of
				ok -> keep_alive(Sock, Work, Deadline, {Count + 1, Errors, Bytes + Size, [elapsed(Started) | Times]});
				{error, _} -> {Count, Errors + 1, Bytes, Times}
			end
	end
.

connect_each(Work = {Request, Size}, Deadline, Acc = {Count, Errors, Bytes, Times})
->
	case erlang:monotonic_time(millisecond) < Deadline of
		false -> Acc;
		true
		->
			Started = erlang:monotonic_time(microsecond),
			Result = case connect() of
				{ok, Sock}
				->
					Exchanged = exchange(Sock, Request, Size),
					_ = gen_tcp:close(Sock),
					Exchanged;
				{error, Reason} -> {error, {connect, Reason}}
			end,
			Next = case Result of
				ok -> {Count + 1, Errors, Bytes + Size, [elapsed(Started) | Times]};
				{error, _} -> {Count, Errors + 1, Bytes, Times}
			end,
			connect_each(Work, Deadline, Next)
	end
.

%% ok, or {error, Why}: the status when it is neither 200 nor 404, or
%% what the socket said.
exchange(Sock, Request, Size)
->
	case gen_tcp:send(Sock, Request) of
		ok
		->
			case gen_tcp:recv(Sock, Size, 10000) of
				{ok, <<"HTTP/1.1 ", Status:3/binary, _/binary>>} when Status =:= <<"200">>; Status =:= <<"404">> -> ok;
				{ok, <<"HTTP/1.1 ", Status:3/binary, _/binary>>} -> {error, {status, Status}};
				{ok, _} -> {error, garbled};
				{error, Reason} -> {error, {recv, Reason, hd(binary:split(Request, <<"\r\n">>))}}
			end;
		{error, Reason} -> {error, {send, Reason}}
	end
.

elapsed(Started) -> erlang:monotonic_time(microsecond) - Started.

connect() -> gen_tcp:connect(?LOOPBACK, ?PORT, [binary, {active, false}, {nodelay, true}], 5000).

%% ---------------------------------------------------------------------
%% WebSocket echo: each client sends a 32-byte text frame and waits for
%% it to come back.
%% ---------------------------------------------------------------------

websocket(#{clients := Clients, seconds := Seconds})
->
	Deadline = erlang:monotonic_time(millisecond) + Seconds * 1000,
	Pids = [spawn_monitor(?MODULE, client, [self(), websocket, keep_alive_ws, Deadline]) || _ <- lists:seq(1, Clients)],
	{Seconds, [collect(Pid, Ref) || {Pid, Ref} <- Pids]}
.

%% ---------------------------------------------------------------------
%% Idle connections: what each costs the server, and whether all of it
%% is given back once they close.
%% ---------------------------------------------------------------------

idle(Count)
->
	quiet(),
	Before = usage(),
	Holder = spawn(?MODULE, holder, [self(), Count, []]),
	receive
		{held, Holder, Held} -> ok
	after 600000 -> Held = 0
	end,
	timer:sleep(500),
	garbage_collect_all(),
	During = usage(),
	Holder ! release,
	timer:sleep(500),
	quiet(),
	After = usage(),
	PerConnection = (maps:get(memory, During) - maps:get(memory, Before)) div max(1, Held),
	io:format("~n~B idle keep-alive connections held (of ~B): ~B bytes each, ~B processes each~n",
		[Held, Count, PerConnection, (maps:get(processes, During) - maps:get(processes, Before)) div max(1, Held)]),
	io:format("after closing them: ~B bytes, ~B processes, ~B ports, ~B connections listed~n~n", [
		maps:get(memory, After) - maps:get(memory, Before),
		maps:get(processes, After) - maps:get(processes, Before),
		maps:get(ports, After) - maps:get(ports, Before),
		maps:get(connections, After)])
.

%% Opens Count connections, each with one request answered so the server
%% has really taken it on, and keeps them until told to let go.
holder(Parent, 0, Socks)
->
	Parent ! {held, self(), length(Socks)},
	receive
		release
		->
			_ = [gen_tcp:close(Sock) || Sock <- Socks],
			ok
	end
;
holder(Parent, Left, Socks)
->
	case answered(connect()) of
		{ok, Sock} -> holder(Parent, Left - 1, [Sock | Socks]);
		{error, Reason}
		->
			io:format("connection ~B failed: ~p~n", [length(Socks) + 1, Reason]),
			holder(Parent, 0, Socks)
	end
.

%% A connection with one request answered on it, or why there is none
%% (system_limit: the VM is out of ports, see +Q at the top).
answered({ok, Sock})
->
	try
		ok = gen_tcp:send(Sock, get("/small.txt", [])),
		_ = read_response(Sock, <<>>),
		{ok, Sock}
	catch
		_:Reason
		->
			_ = gen_tcp:close(Sock),
			{error, Reason}
	end
;
answered(Error) -> Error.

usage()
->
	#{
		memory => erlang:memory(total),
		processes => erlang:system_info(process_count),
		ports => erlang:system_info(port_count),
		connections => ets:info(twbs_connections, size)}
.

garbage_collect_all() -> _ = [erlang:garbage_collect(Pid) || Pid <- erlang:processes()], ok.

%% Waits (up to 20 s) for the connections of the last scenario to close,
%% so they don't count as this one's.
quiet() -> quiet(40).

quiet(0) -> garbage_collect_all();
quiet(Tries)
->
	case ets:info(twbs_connections, size) of
		0 -> garbage_collect_all();
		_
		->
			timer:sleep(500),
			quiet(Tries - 1)
	end
.

%% ---------------------------------------------------------------------
%% Soak: mixed traffic for a long time.
%% ---------------------------------------------------------------------

%% Options: minutes (default 10), clients (default 20).
-spec soak(map()) -> ok | {error, term()}.
soak(Opts0)
->
	Opts = maps:merge(#{minutes => 10, clients => 20}, Opts0),
	ok = start(docroot(), Opts#{rate_limit => #{requests => 1000000000, per => 60}}),
	try
		soak_run(Opts)
	after
		stop()
	end
.

soak_run(#{minutes := Minutes, clients := Clients})
->
	garbage_collect_all(),
	Before = usage(),
	Deadline = erlang:monotonic_time(millisecond) + Minutes * 60000,
	io:format("~ntwbs soak test: ~B clients for ~B minutes~n~n", [Clients, Minutes]),
	Columns = ["minute", "requests", "memory MB", "procs", "ports", "connections", "rate rows"],
	io:format("~8s ~12s ~10s ~8s ~8s ~12s ~10s~n", Columns),
	Counter = counters:new(1, [write_concurrency]),
	Pids = [spawn_monitor(?MODULE, mixer, [self(), Counter, N, Deadline]) || N <- lists:seq(1, Clients)],
	sample(Deadline, Counter, 0),
	Results = [collect(Pid, Ref) || {Pid, Ref} <- Pids],
	timer:sleep(1000),
	quiet(),
	After = usage(),
	Requests = lists:sum([Count || {Count, _, _, _} <- Results]),
	Errors = lists:sum([Failed || {_, Failed, _, _} <- Results]),
	Whys = lists:foldl(fun merge_whys/2, #{}, [Why || {_, _, _, Why} <- Results, is_map(Why)]),
	Growth = maps:get(memory, After) - maps:get(memory, Before),
	io:format("~n~B requests, ~B errors; afterwards: ~B bytes, ~B processes, ~B ports, ~B connections listed~n", [
		Requests, Errors, Growth,
		maps:get(processes, After) - maps:get(processes, Before),
		maps:get(ports, After) - maps:get(ports, Before),
		maps:get(connections, After)]),
	_ = [io:format("  ~B x ~p~n", [Times, Why]) || {Why, Times} <- lists:reverse(lists:keysort(2, maps:to_list(Whys)))],
	Leaked = maps:get(processes, After) > maps:get(processes, Before) + 5 orelse maps:get(connections, After) > 0,
	case {Errors, Leaked} of
		{0, false} -> ok;
		_ -> {error, #{errors => Errors, leaked => Leaked}}
	end
.

merge_whys(Whys, Acc) -> maps:fold(fun add_why/3, Acc, Whys).

add_why(Why, Times, Acc) -> Acc#{Why => maps:get(Why, Acc, 0) + Times}.

sample(Deadline, Counter, Minute)
->
	Usage = usage(),
	Requests = counters:get(Counter, 1),
	io:format("~8B ~12B ~10.1f ~8B ~8B ~12B ~10B~n", [
		Minute, Requests, maps:get(memory, Usage) / 1048576, maps:get(processes, Usage),
		maps:get(ports, Usage), maps:get(connections, Usage), ets:info(twbs_rates, size)]),
	Left = Deadline - erlang:monotonic_time(millisecond),
	case Left > 0 of
		true
		->
			timer:sleep(min(60000, Left)),
			sample(Deadline, Counter, Minute + 1);
		false -> ok
	end
.

%% One soak client: keep-alive requests of several kinds, with a new
%% connection every so often, and now and then one that gives up halfway.
mixer(Parent, Counter, N, Deadline)
->
	rand:seed(exsss, {N, N, N}),
	Requests = [
		get("/small.txt", []),
		get("/t/x", []),
		get("/missing.txt", []),
		get("/t/items?limit=5", [{"X-Api-Key", "key-1"}])],
	Works = [{Request, response_size(Request)} || Request <- Requests],
	Parent ! {self(), mix(Works, Deadline, Counter, {0, 0, 0, #{}})}
.

%% {Count, Errors, Bytes, #{Why => Times}}
mix(Works, Deadline, Counter, Acc = {Count, Errors, Bytes, Whys})
->
	case {erlang:monotonic_time(millisecond) < Deadline, connect()} of
		{false, Connected}
		->
			_ = [gen_tcp:close(Sock) || {ok, Sock} <- [Connected]],
			Acc;
		{true, {error, Reason}}
		->
			timer:sleep(100),
			mix(Works, Deadline, Counter, {Count, Errors + 1, Bytes, tally({connect, Reason}, Whys)});
		{true, {ok, Sock}}
		->
			Done = [exchange(Sock, Request, Size) || _ <- lists:seq(1, 50), {Request, Size} <- Works],
			%% Now and then half a request, then gone: the server must clean up.
			case rand:uniform(10) of
				1 -> _ = gen_tcp:send(Sock, <<"GET /t/x HTTP/1.1\r\nHost:">>);
				_ -> ok
			end,
			_ = gen_tcp:close(Sock),
			Good = length([ok || ok <- Done]),
			counters:add(Counter, 1, Good),
			Failed = [Why || {error, Why} <- Done],
			Tallied = lists:foldl(fun tally/2, Whys, Failed),
			mix(Works, Deadline, Counter, {Count + Good, Errors + length(Failed), Bytes, Tallied})
	end
.

tally(Why, Whys) -> maps:update_with(Why, fun increment/1, 1, Whys).

increment(N) -> N + 1.

%% ---------------------------------------------------------------------
%% Server and report
%% ---------------------------------------------------------------------

docroot()
->
	Dir = twbs_test_lib:tmp_dir(),
	_ = twbs_test_lib:write_file(Dir, "small.txt", binary:copy(<<"x">>, 100)),
	_ = twbs_test_lib:write_file(Dir, "large.bin", crypto:strong_rand_bytes(1048576)),
	Dir
.

start(Dir, Opts)
->
	Log = case maps:get(access_log, Opts, false) of
		true -> filename:join(Dir, "access.log");
		false -> false
	end,
	Server = #{
		port => ?PORT,
		docroot => Dir,
		routes => [{"/t", twbs_test_handler}],
		max_connections => 100000,
		access_log => Log,
		rate_limit => maps:get(rate_limit, Opts, false),
		file_cache => maps:get(file_cache, Opts, 1000),
		%% Opening thousands of connections one by one can take longer than
		%% the usual 30 s of idle time on a slow machine.
		limits => #{max_client_connections => 100000, idle_timeout => 600000}},
	{ok, _} = twbs:start(Server),
	%% Printing a line per request would measure the console, not twbs.
	Quiet = {fun logger_filters:domain/2, {stop, equal, [twbs, access]}},
	_ = logger:add_handler_filter(twbs_console, load_quiet, Quiet),
	ok
.

stop() -> ok = twbs:stop().

report(Name, {Seconds, Results})
->
	Count = lists:sum([C || {C, _, _, _} <- Results] ++ [C || {C, _, _, _, _} <- Results]),
	Errors = lists:sum([E || {_, E, _, _} <- Results] ++ [E || {_, E, _, _, _} <- Results]),
	Bytes = lists:sum([B || {_, _, B, _} <- Results]),
	Times = lists:sort(lists:append([T || {_, _, _, T} <- Results])),
	io:format("~-28s ~10B ~10B ~8.2f ~8.2f ~8.2f ~7B ~10.1f~n", [
		Name, Count, Count div Seconds,
		percentile(Times, 0.5), percentile(Times, 0.99), percentile(Times, 0.999),
		Errors, Bytes / Seconds / 1048576])
.

percentile([], _Share) -> 0.0;
percentile(Sorted, Share) -> lists:nth(max(1, round(Share * length(Sorted))), Sorted) / 1000.
