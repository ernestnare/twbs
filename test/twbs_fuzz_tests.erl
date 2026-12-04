-module(twbs_fuzz_tests).

%% Random input for every parser twbs has: mutated HTTP requests and
%% WebSocket frames sent to a running server, and mutated form data and
%% random JSON for twbs_multipart and twbs_validate on their own.
%%
%% Whatever arrives, the server must answer with a well-formed status line
%% (or WebSocket frames) or close the connection, log no crash, and keep
%% serving; the parsers must return a result, never raise.
%%
%% Every run starts from a seed, so a failure can be repeated. The seed and
%% the number of runs can be changed from the environment:
%%
%%   $env:TWBS_FUZZ_SEED = "7"; $env:TWBS_FUZZ_RUNS = "5000"
%%   rebar3 eunit --module=twbs_fuzz_tests

-include_lib("eunit/include/eunit.hrl").

-define(SEED, 1).
-define(RUNS, 300).
-define(READ_TIMEOUT, 5000).

%% Crashes the test handler and callback make on purpose.
-define(EXPECTED, [<<"boom">>, <<"not_a_response">>, <<"middleware_boom">>]).

%% Pieces worth putting into a request: framing, encodings, path tricks
%% and numbers on the edge.
-define(TOKENS, [
	<<"\r\n">>, <<"\r\n\r\n">>, <<"\n">>, <<":">>, <<" ">>, <<"\t">>, <<",">>, <<";">>, <<"=">>, <<"\"">>,
	<<"%">>, <<"%00">>, <<"%2e%2e/">>, <<"%ff">>, <<"../">>, <<"//">>, <<"?">>, <<"#">>, <<0>>, <<255, 254>>,
	<<"Transfer-Encoding: chunked\r\n">>, <<"Content-Length: 5\r\n">>, <<"Content-Length: 99999999999999999999\r\n">>,
	<<"Content-Length: -1\r\n">>, <<"Expect: 100-continue\r\n">>, <<"Host: a\r\n">>, <<"Connection: close\r\n">>,
	<<"Connection: Upgrade\r\nUpgrade: websocket\r\n">>, <<"Range: bytes=0-1,5-\r\n">>, <<"ffffffffffffffff\r\n">>,
	<<"0\r\n\r\n">>, <<"--XyZ\r\n">>, <<"--XyZ--">>, <<"boundary=">>, <<"{\"name\":">>, <<"[[[[[[">>,
	<<"9999999999999999999999">>, <<"-0.0e999">>, <<"\\u0000">>]).

%% ---------------------------------------------------------------------
%% HTTP
%% ---------------------------------------------------------------------

http_test_() -> {timeout, 300, ?_test(http())}.

http()
->
	seed(http),
	Dir = twbs_test_lib:tmp_dir(),
	twbs_test_lib:write_file(Dir, "index.html", <<"<h1>fuzz</h1>">>),
	{ok, Server} = twbs:start(#{
		port => twbs_test_lib:port(),
		docroot => Dir,
		upload_dir => filename:join(Dir, "uploads"),
		routes => [{"/t", twbs_test_handler}, {"/demo", twbs_demo}, {"/p/:id/x", twbs_test_handler}],
		hosts => #{"*.fuzz.test" => #{routes => [{"/", twbs_test_handler}]}},
		secret => <<"fuzz-secret-fuzz-secret-fuzz-secret!">>,
		session => #{},
		csrf => true,
		middleware => [{twbs_test_middleware, "fuzz"}],
		cache_control => [{"/assets/", 60}, {"*.html", "no-store"}],
		auth => [{"/t/private", ["secret"]}],
		cors => #{origins => ["http://app.example"]},
		limits => #{
			max_body => 4096,
			max_upload => 16384,
			idle_timeout => 500,
			header_timeout => 500,
			body_timeout => 500,
			handler_timeout => 1500}}),
	ok = twbs_test_lib:capture_logs(),
	try
		_ = [http_run(Run, mutate(pick(base_requests()))) || Run <- lists:seq(1, runs())],
		timer:sleep(200),
		?assertEqual([], unexpected_errors()),
		?assertEqual(Server, whereis(twbs)),
		?assertMatch({200, _, <<"<h1>fuzz</h1>">>}, twbs_test_lib:req("GET", "/"))
	after
		twbs_test_lib:stop_capture(),
		twbs:stop()
	end
.

base_requests()
->
	Form = twbs_test_lib:form([{<<"title">>, none, <<"Hi">>}, {<<"file">>, <<"a.txt">>, <<"abc">>}]),
	[
		<<"GET / HTTP/1.1\r\nHost: localhost\r\nAccept: text/html\r\nAccept-Encoding: gzip\r\n\r\n">>,
		<<"GET /index.html HTTP/1.1\r\nHost: x\r\nRange: bytes=2-5\r\nIf-None-Match: \"x\"\r\n\r\n">>,
		<<"GET /t/items?limit=10&active=true&tag=red&tag=green HTTP/1.1\r\nHost: x\r\nX-Api-Key: key-1\r\n\r\n">>,
		<<"GET /t/items/7 HTTP/1.1\r\nHost: x\r\nAccept: application/json\r\n\r\n">>,
		request("POST", "/t/items", "application/json", <<"{\"name\":\"ab\",\"size\":1.5,\"tags\":[\"x\"]}">>),
		request("POST", "/t/forms", "multipart/form-data; boundary=XyZ", Form),
		request("POST", "/t/upload", "multipart/form-data; boundary=XyZ", Form),
		<<"POST /t/x HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n">>,
		<<"OPTIONS /t/x HTTP/1.1\r\nHost: x\r\nOrigin: http://app.example\r\n",
			"Access-Control-Request-Method: PUT\r\n\r\n">>,
		<<"GET /t/private HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer secret\r\n\r\n">>,
		<<"GET /demo?name=Ada HTTP/1.0\r\n\r\n">>,
		<<"GET /demo/hello/Ada HTTP/1.1\r\nHost: x\r\n\r\nGET /healthz HTTP/1.1\r\nHost: x\r\n\r\n">>,
		<<"GET /t/stream HTTP/1.1\r\nHost: x\r\n\r\n">>,
		<<"GET /t/session HTTP/1.1\r\nHost: a.fuzz.test\r\n",
			"Cookie: twbs_session=eyJkIjp7fX0.abc; twbs_csrf=x.y\r\n\r\n">>,
		<<"POST /t/session HTTP/1.1\r\nHost: x\r\nCookie: a=1; twbs_csrf=x.y\r\nX-CSRF-Token: x.y\r\n",
			"Content-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}">>,
		<<"GET /p/a%20b/x/y HTTP/1.1\r\nHost: x\r\nX-Request-Id: fuzz-1\r\n\r\n">>,
		<<"GET /old/x HTTP/1.1\r\nHost: x\r\nX-Block: 1\r\n\r\n">>,
		<<"GET /t/ws HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n",
			"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n">>]
.

request(Method, Path, Type, Body)
->
	Head = [Method, " ", Path, " HTTP/1.1\r\nHost: x\r\nContent-Type: ", Type, "\r\n"],
	iolist_to_binary([Head, "Content-Length: ", integer_to_list(byte_size(Body)), "\r\n\r\n", Body])
.

%% Sends the request, says it is finished, and reads until the server
%% closes. Whatever came back must start with a status line.
http_run(Run, Request)
->
	{ok, Sock} = gen_tcp:connect("localhost", twbs_test_lib:port(), [binary, {active, false}]),
	_ = gen_tcp:send(Sock, Request),
	_ = gen_tcp:shutdown(Sock, write),
	Response = read_closed(Sock, <<>>),
	ok = gen_tcp:close(Sock),
	?assertEqual({Run, Request, ok}, {Run, Request, status_line(Response)}),
	?assertEqual({Run, Request, []}, {Run, Request, unexpected_errors()})
.

status_line(<<>>) -> ok;
status_line(<<"HTTP/1.1 ", A, B, C, " ", _/binary>>) when A >= $1, A =< $5, B >= $0, B =< $9, C >= $0, C =< $9 -> ok;
status_line(Response) -> {bad_response, binary:part(Response, 0, min(60, byte_size(Response)))}.

read_closed(Sock, Acc)
->
	case gen_tcp:recv(Sock, 0, ?READ_TIMEOUT) of
		{ok, Data} -> read_closed(Sock, <<Acc/binary, Data/binary>>);
		{error, closed} -> Acc;
		{error, Reason} -> error({no_close, Reason, Acc})
	end
.

%% ---------------------------------------------------------------------
%% WebSockets: mutated frames after a good handshake. Every byte the
%% server sends back must be a whole frame of a known kind, and a close
%% frame must carry a code the server may send.
%% ---------------------------------------------------------------------

websocket_test_() -> {timeout, 300, ?_test(websocket())}.

%% Every run needs its handshake, and the runs follow each other fast: the
%% server's side of a run can still be finishing, and counted, when the
%% next ones connect. On a slow machine 64 of them added up to
%% max_client_connections' default, and a handshake got 503. The limit
%% isn't what this tests, so it is max_connections' default here.
websocket()
->
	seed(websocket),
	{ok, Server} = twbs:start(#{
		port => twbs_test_lib:port(),
		docroot => twbs_test_lib:tmp_dir(),
		routes => [{"/t", twbs_test_handler}],
		limits => #{max_client_connections => 1024}}),
	ok = twbs_test_lib:capture_logs(),
	try
		_ = [websocket_run(Run, mutate(iolist_to_binary(pick(base_frames())))) || Run <- lists:seq(1, runs())],
		timer:sleep(200),
		?assertEqual([], unexpected_errors()),
		?assertEqual(Server, whereis(twbs))
	after
		twbs_test_lib:stop_capture(),
		twbs:stop()
	end
.

base_frames()
->
	[
		[frame(1, 1, <<"hello">>), frame(1, 2, <<1, 2, 3>>)],
		[frame(0, 1, <<"he">>), frame(1, 9, <<"ping">>), frame(1, 0, <<"llo">>)],
		[frame(1, 1, binary:copy(<<"x">>, 200)), frame(1, 10, <<>>)],
		[frame(1, 2, binary:copy(<<7>>, 300)), frame(1, 8, <<1000:16, "bye">>)],
		[frame(1, 1, <<"héllo"/utf8>>), frame(1, 8, <<>>)]]
.

%% A masked frame, as a client sends it. The mask comes from rand, so a
%% seed repeats a run exactly.
frame(Fin, Op, Payload)
->
	Mask = rand:bytes(4),
	Size = byte_size(Payload),
	Length = case Size of
		_ when Size < 126 -> <<1:1, Size:7>>;
		_ -> <<1:1, 126:7, Size:16>>
	end,
	Masked = crypto:exor(Payload, binary:part(binary:copy(Mask, Size div 4 + 1), 0, Size)),
	[<<Fin:1, 0:3, Op:4>>, Length, Mask, Masked]
.

websocket_run(Run, Frames)
->
	{101, _, Sock} = twbs_test_lib:ws_open("/t/ws", []),
	{1, <<"hello">>} = twbs_test_lib:ws_recv(Sock),
	_ = gen_tcp:send(Sock, Frames),
	_ = gen_tcp:shutdown(Sock, write),
	Buffered = case erase({ws_buffer, Sock}) of
		undefined -> <<>>;
		Bytes -> Bytes
	end,
	Answer = read_closed(Sock, Buffered),
	ok = gen_tcp:close(Sock),
	?assertEqual({Run, Frames, ok}, {Run, Frames, server_frames(Answer)}),
	?assertEqual({Run, Frames, []}, {Run, Frames, unexpected_errors()})
.

server_frames(<<>>) -> ok;
server_frames(<<1:1, 0:3, Op:4, 0:1, 126:7, Len:16, Payload:Len/binary, Rest/binary>>)
->
	server_frame(Op, Payload, Rest)
;
server_frames(<<1:1, 0:3, Op:4, 0:1, 127:7, Len:64, Payload:Len/binary, Rest/binary>>)
->
	server_frame(Op, Payload, Rest)
;
server_frames(<<1:1, 0:3, Op:4, 0:1, Len:7, Payload:Len/binary, Rest/binary>>) when Len < 126
->
	server_frame(Op, Payload, Rest)
;
server_frames(Bytes) -> {bad_frame, binary:part(Bytes, 0, min(20, byte_size(Bytes)))}.

server_frame(8, <<Code:16, _/binary>>, Rest)
->
	case lists:member(Code, [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011]) orelse Code >= 3000 of
		true -> server_frames(Rest);
		false -> {bad_close_code, Code}
	end
;
server_frame(Op, _Payload, Rest) when Op =:= 1; Op =:= 2; Op =:= 9; Op =:= 10 -> server_frames(Rest);
server_frame(Op, _Payload, _Rest) -> {bad_opcode, Op}.

%% ---------------------------------------------------------------------
%% twbs_multipart: mutated form data, in memory and from a file. Parts
%% files must exist after a success and be gone after an error.
%% ---------------------------------------------------------------------

multipart_test_() -> {timeout, 300, ?_test(multipart())}.

multipart()
->
	seed(multipart),
	Dir = twbs_test_lib:tmp_dir(),
	Bases = [
		twbs_test_lib:form([{<<"a">>, none, <<"1">>}, {<<"f">>, <<"f.bin">>, binary:copy(<<"data">>, 50)}]),
		twbs_test_lib:form([{<<"x">>, <<"x.txt">>, <<"\r\n--XyZ looks like a boundary\r\n">>}]),
		<<"preamble\r\n--XyZ\r\nContent-Disposition: form-data; name=\"q\"\r\n\r\nv\r\n--XyZ--\r\nepilogue">>],
	_ = [multipart_run(Run, Dir, mutate(pick(Bases))) || Run <- lists:seq(1, runs() * 3)],
	ok
.

multipart_run(Run, Dir, Body)
->
	Plain = <<"multipart/form-data; boundary=XyZ">>,
	Type = pick([Plain, <<"multipart/form-data; boundary=\"XyZ\"">>, mutate(Plain)]),
	?assertEqual({Run, Body, ok}, {Run, Body, parsed(twbs_multipart:parse(Type, Body))}),
	%% Files are slow to make on Windows, so only every fifth run.
	case Run rem 5 of
		0 -> multipart_file_run(Run, Dir, Type, Body);
		_ -> ok
	end
.

multipart_file_run(Run, Dir, Type, Body)
->
	File = twbs_test_lib:write_file(Dir, "body_" ++ integer_to_list(Run), Body),
	Req = #{headers => [{<<"content-type">>, Type}], body => <<>>, body_file => File},
	Result = twbs_multipart:parse(Req),
	?assertEqual({Run, Body, ok}, {Run, Body, parsed(Result)}),
	PartFiles = filelib:wildcard(File ++ ".part*"),
	?assertEqual({Run, Body, lists:sort(PartFiles)}, {Run, Body, lists:sort(part_files(Result))}),
	_ = [file:delete(Path) || Path <- [File | PartFiles]],
	ok
.

parsed({ok, Parts}) when is_list(Parts)
->
	case lists:all(fun is_part/1, Parts) of
		true -> ok;
		false -> {bad_parts, Parts}
	end
;
parsed({error, Reason}) when is_atom(Reason) -> ok;
parsed(Other) -> {bad_result, Other}.

is_part(#{name := Name, content_type := Type, headers := Headers, body := Body})
->
	is_binary(Name) andalso is_binary(Type) andalso is_list(Headers) andalso (is_binary(Body) orelse is_tuple(Body))
;
is_part(_Part) -> false.

part_files({ok, Parts}) -> [unicode:characters_to_list(Path) || #{body := {file, Path, _}} <- Parts];
part_files(_Error) -> [].

%% ---------------------------------------------------------------------
%% twbs_validate: random JSON against the schemas of the example APIs.
%% The answer must always be a list of {Field, Message} binaries.
%% ---------------------------------------------------------------------

schema_test_() -> {timeout, 300, ?_test(schemas())}.

schemas()
->
	seed(schemas),
	Docs = [spec(twbs_test_handler), spec(users_api)],
	_ = [schema_run(Run, pick(Docs), json_value(4)) || Run <- lists:seq(1, runs() * 10)],
	ok
.

spec(Module) -> json:decode(iolist_to_binary(json:encode(Module:openapi()))).

schema_run(Run, Doc = #{<<"components">> := #{<<"schemas">> := Schemas}}, Value)
->
	Name = pick(maps:keys(Schemas)),
	Schema = #{<<"$ref">> => <<"#/components/schemas/", Name/binary>>},
	Problems = twbs_validate:schema(Schema, Value, Doc),
	?assertEqual({Run, Name, Value, true}, {Run, Name, Value, problem_list(Problems)})
.

problem_list(Problems) when is_list(Problems)
->
	lists:all(fun is_problem/1, Problems)
;
problem_list(_Problems) -> false.

is_problem({Field, Message}) -> is_binary(Field) andalso is_binary(Message);
is_problem(_Problem) -> false.

%% Values the way json:decode makes them, with keys and text the schemas
%% care about mixed in.
json_value(0) -> leaf();
json_value(Depth)
->
	case rand:uniform(6) of
		1 -> maps:from_list([{pick(keys()), json_value(Depth - 1)} || _ <- lists:seq(1, rand:uniform(5) - 1)]);
		2 -> [json_value(Depth - 1) || _ <- lists:seq(1, rand:uniform(5) - 1)];
		_ -> leaf()
	end
.

keys()
->
	[
		<<"name">>, <<"size">>, <<"tags">>, <<"point">>, <<"kind">>, <<"code">>, <<"note">>, <<"owner">>,
		<<"id">>, <<"email">>, <<"error">>, <<"x">>, <<>>]
.

leaf()
->
	pick([
		null, true, false, 0, -1, 1, 2, 7, 1.5, 0.1, -0.0, 1.0e300, 12345678901234567890123,
		<<>>, <<"a">>, <<"ab">>, <<"abcdef">>, <<"ABC">>, <<"héllo"/utf8>>, <<"ada@example.com">>,
		<<"not an email">>, <<"2024-02-30">>, <<"2024-01-01T10:00:00Z">>, <<"a">>, <<"b">>,
		<<"123e4567-e89b-12d3-a456-426614174000">>, <<"::1">>, <<"256.1.1.1">>, rand:bytes(rand:uniform(8))])
.

%% ---------------------------------------------------------------------
%% Mutation
%% ---------------------------------------------------------------------

%% One to four random changes: a byte flipped, bytes or a token put in, a
%% stretch dropped or repeated, or the end cut off.
mutate(Bin) -> mutate(Bin, rand:uniform(4)).

mutate(Bin, 0) -> Bin;
mutate(Bin, Left) -> mutate(change(rand:uniform(6), Bin), Left - 1).

change(_Kind, <<>>) -> pick(?TOKENS);
change(1, Bin)
->
	Pos = rand:uniform(byte_size(Bin)) - 1,
	<<Before:Pos/binary, _, After/binary>> = Bin,
	<<Before/binary, (rand:uniform(256) - 1), After/binary>>
;
change(2, Bin) -> insert(Bin, rand:bytes(rand:uniform(16)));
change(3, Bin) -> insert(Bin, pick(?TOKENS));
change(4, Bin)
->
	{Pos, Len} = stretch(Bin),
	<<Before:Pos/binary, _:Len/binary, After/binary>> = Bin,
	<<Before/binary, After/binary>>
;
change(5, Bin)
->
	{Pos, Len} = stretch(Bin),
	<<Before:Pos/binary, Part:Len/binary, After/binary>> = Bin,
	<<Before/binary, Part/binary, Part/binary, After/binary>>
;
change(6, Bin) -> binary:part(Bin, 0, rand:uniform(byte_size(Bin)) - 1).

insert(Bin, Piece)
->
	Pos = rand:uniform(byte_size(Bin) + 1) - 1,
	<<Before:Pos/binary, After/binary>> = Bin,
	<<Before/binary, Piece/binary, After/binary>>
.

%% {Start, Length} of a random stretch of Bin, at most 64 bytes.
stretch(Bin)
->
	Pos = rand:uniform(byte_size(Bin)) - 1,
	{Pos, rand:uniform(min(64, byte_size(Bin) - Pos))}
.

pick(List) -> lists:nth(rand:uniform(length(List)), List).

%% ---------------------------------------------------------------------

%% Each test seeds on its own, so one can be repeated alone.
seed(Test)
->
	Seed = env("TWBS_FUZZ_SEED", ?SEED),
	_ = rand:seed(exsss, {Seed, erlang:phash2(Test), 1}),
	io:format(user, "~nfuzz ~p: seed ~B, ~B runs~n", [Test, Seed, runs()])
.

runs() -> env("TWBS_FUZZ_RUNS", ?RUNS).

env(Name, Default)
->
	case os:getenv(Name) of
		false -> Default;
		Text -> list_to_integer(Text)
	end
.

%% Errors logged since the last look, except the crashes the test handler
%% makes on purpose.
unexpected_errors()
->
	receive
		{logged, Level, Text} when Level =:= error; Level =:= critical; Level =:= alert; Level =:= emergency
		->
			case [Part || Part <- ?EXPECTED, binary:match(Text, Part) =/= nomatch] of
				[] -> [Text | unexpected_errors()];
				_ -> unexpected_errors()
			end;
		{logged, _Level, _Text} -> unexpected_errors()
	after 0 -> []
	end
.
