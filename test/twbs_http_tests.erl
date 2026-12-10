-module(twbs_http_tests).

%% HTTP behaviour of a running server: static files, routes, auth, CORS,
%% the users API, request parsing rules, OpenAPI and the access log.

-include_lib("eunit/include/eunit.hrl").

-import(twbs_test_lib, [req/2, req/3, req/4, raw/1, header/2]).

-define(TOKEN, "t0ken").
-define(AUTH, {"Authorization", "Bearer " ++ ?TOKEN}).
-define(JSON, {"Content-Type", "application/json"}).

http_test_() -> {setup, fun setup/0, fun cleanup/1, fun tests/1}.

setup()
->
	Dir = twbs_test_lib:tmp_dir(),
	Www = filename:join(Dir, "www"),
	twbs_test_lib:write_file(Www, "index.html", <<"<h1>home</h1>">>),
	twbs_test_lib:write_file(Www, "page.txt", binary:copy(<<"hello twbs ">>, 400)),
	twbs_test_lib:write_file(Www, "big.bin", crypto:strong_rand_bytes(300000)),
	twbs_test_lib:write_file(Www, "app.wasm", <<0, "asm", 1, 0, 0, 0>>),
	twbs_test_lib:write_file(Www, "font.woff2", <<"wOF2">>),
	twbs_test_lib:write_file(Www, "guide/index.html", <<"<a href=\"page.html\">page</a>">>),
	{ok, _} = users_api:start(#{file => filename:join(Dir, "users.dets")}),
	Log = filename:join(Dir, "access.log"),
	{ok, _} = twbs:start(#{
		port => twbs_test_lib:port(),
		docroot => Www,
		routes => [{"/api/users", users_api}, {"/demo", twbs_demo}, {"/t", twbs_test_handler}],
		auth => [{"/api", [?TOKEN]}],
		cors => #{origins => ["http://app.example"]},
		access_log => Log}),
	#{dir => Dir, www => Www, log => Log}
.

cleanup(_Ctx)
->
	ok = twbs:stop(),
	ok = users_api:stop()
.

tests(Ctx)
->
	[
		{"index.html for /", ?_test(index())},
		{"Date and Server headers", ?_test(date_header())},
		{"ETag and If-None-Match", ?_test(etag())},
		{"Last-Modified and If-Modified-Since", ?_test(last_modified())},
		{"byte ranges", ?_test(ranges())},
		{"gzip for text files", ?_test(gzip(Ctx))},
		{"gzipped files kept per version", ?_test(gzip_kept(Ctx))},
		{"big file streamed intact, HEAD length", ?_test(big_file(Ctx))},
		{"path traversal refused", ?_test(traversal())},
		{"POST to a static file", ?_test(static_post())},
		{"missing file", ?_test(?assertMatch({404, _, _}, req("GET", "/nope.txt")))},
		{"demo handler", ?_test(demo())},
		{"crashing handler gives 500", ?_test(crash())},
		{"auth", ?_test(auth())},
		{"CORS", ?_test(cors())},
		{"users API with a token", ?_test(users())},
		{"chunked upload", ?_test(chunked())},
		{"body limits and encodings", ?_test(bodies())},
		{"Host and Expect rules", ?_test(host_and_expect())},
		{"field values, versions and methods (RFC 9110, 9112)", ?_test(message_rules())},
		{"handlers can't change the framing", ?_test(handler_framing())},
		{"If-Match and If-Unmodified-Since", ?_test(preconditions())},
		{"keep-alive", ?_test(keep_alive())},
		{"heads read at once, the bytes after them kept", ?_test(reads())},
		{"JSON errors for JSON clients", ?_test(json_errors())},
		{"openapi.json marks protected paths", ?_test(openapi())},
		{"access log", ?_test(access_log(Ctx))},
		{"header and URL size limits", ?_test(header_limits())},
		{"security headers", ?_test(security_headers())},
		{"file types", ?_test(file_types())},
		{"users list in pages", ?_test(paging())},
		{"email addresses checked", ?_test(emails())},
		{"names up to 100 characters", ?_test(long_names())},
		{"an email belongs to one user", ?_test(unique_emails())},
		{"PATCHes at the same time don't undo each other", ?_test(concurrent_patches())},
		{"folder without its slash is redirected", ?_test(folder_slash())},
		{"docs page checks the CDN files", ?_test(docs_integrity())}
	]
.

index() -> ?assertMatch({200, _, <<"<h1>home</h1>">>}, req("GET", "/")).

date_header()
->
	{200, Headers, _} = req("GET", "/"),
	?assertMatch(<<_:3/binary, ", ", _/binary>>, header("date", Headers)),
	?assertEqual(<<"twbs">>, header("server", Headers))
.

etag()
->
	{200, Headers, _} = req("GET", "/page.txt"),
	ETag = header("etag", Headers),
	?assertEqual(<<"no-cache">>, header("cache-control", Headers)),
	?assertMatch({304, _, <<>>}, req("GET", "/page.txt", [{"If-None-Match", ETag}])),
	?assertMatch({304, _, <<>>}, req("GET", "/page.txt", [{"If-None-Match", [<<"W/">>, ETag]}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"If-None-Match", "\"other\""}]))
.

last_modified()
->
	{200, Headers, _} = req("GET", "/page.txt"),
	Date = header("last-modified", Headers),
	?assertMatch({304, _, _}, req("GET", "/page.txt", [{"If-Modified-Since", Date}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"If-Modified-Since", "Sat, 01 Jan 2000 00:00:00 GMT"}])),
	%% The older date forms count too.
	?assertMatch({304, _, _}, req("GET", "/page.txt", [{"If-Modified-Since", "Fri Dec 31 23:59:59 2100"}]))
.

ranges()
->
	{206, Headers, Body} = req("GET", "/page.txt", [{"Range", "bytes=0-9"}]),
	?assertEqual(<<"hello twbs">>, Body),
	?assertEqual(<<"bytes 0-9/4400">>, header("content-range", Headers)),
	%% The unit is compared without case.
	?assertMatch({206, _, <<"hello twbs">>}, req("GET", "/page.txt", [{"Range", "Bytes=0-9"}])),
	?assertMatch({206, _, <<"twbs ">>}, req("GET", "/page.txt", [{"Range", "bytes=-5"}])),
	?assertMatch({416, _, _}, req("GET", "/page.txt", [{"Range", "bytes=99999-"}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"Range", "bytes=0-1,5-6"}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"Range", "bytes=0-9"}, {"If-Range", "\"old\""}]))
.

gzip(#{www := Www})
->
	{ok, Original} = file:read_file(filename:join(Www, "page.txt")),
	{200, Headers, Body} = req("GET", "/page.txt", [{"Accept-Encoding", "gzip, br"}]),
	?assertEqual(<<"gzip">>, header("content-encoding", Headers)),
	?assertEqual(Original, zlib:gunzip(Body)),
	?assert(byte_size(Body) < byte_size(Original)),
	{200, Plain, _} = req("GET", "/page.txt", [{"Accept-Encoding", "gzip;q=0"}]),
	?assertEqual(undefined, header("content-encoding", Plain))
.

%% A text file too big for the file cache is compressed once and the result
%% kept, until the file changes.
gzip_kept(#{www := Www})
->
	Old = binary:copy(<<"var a = 1;\n">>, 10000),
	twbs_test_lib:write_file(Www, "app.js", Old),
	{200, _, First} = req("GET", "/app.js", [{"Accept-Encoding", "gzip"}]),
	?assertEqual(Old, zlib:gunzip(First)),
	?assertEqual([First], kept_gzips("app.js")),
	?assertMatch({200, _, First}, req("GET", "/app.js", [{"Accept-Encoding", "gzip"}])),
	New = binary:copy(<<"var b = 22;\n">>, 10000),
	twbs_test_lib:write_file(Www, "app.js", New),
	timer:sleep(1100),
	{200, _, Second} = req("GET", "/app.js", [{"Accept-Encoding", "gzip"}]),
	?assertEqual(New, zlib:gunzip(Second)),
	?assert(lists:member(Second, kept_gzips("app.js")))
.

kept_gzips(Name)
->
	[Gzipped || {{File, _, _}, Gzipped} <- ets:tab2list(twbs_gzips), string:equal(filename:basename(File), Name)]
.

big_file(#{www := Www})
->
	{ok, Original} = file:read_file(filename:join(Www, "big.bin")),
	?assertMatch({200, _, Original}, req("GET", "/big.bin")),
	{200, Headers, <<>>} = req("HEAD", "/big.bin"),
	?assertEqual(<<"300000">>, header("content-length", Headers))
.

traversal()
->
	?assertMatch({403, _, _}, raw(<<"GET /..%2Fsrc%2Ftwbs.erl HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({403, _, _}, raw(<<"GET /%2e%2e/src/twbs.erl HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>))
.

static_post()
->
	{405, Headers, _} = req("POST", "/page.txt", [], <<"x">>),
	?assertEqual(<<"GET, HEAD">>, header("allow", Headers))
.

demo()
->
	{200, _, Body} = req("GET", "/demo?name=%3Cb%3EAda"),
	?assertNotEqual(nomatch, binary:match(Body, <<"Hello, &lt;b&gt;Ada!">>))
.

crash()
->
	?assertMatch({500, _, _}, req("GET", "/t/crash")),
	?assertMatch({500, _, _}, req("GET", "/t/bad"))
.

auth()
->
	{401, Headers, _} = req("GET", "/api/users"),
	?assertEqual(<<"Bearer realm=\"twbs\"">>, header("www-authenticate", Headers)),
	?assertMatch({401, _, _}, req("GET", "/api/users", [{"Authorization", "Bearer wrong"}])),
	?assertMatch({200, _, _}, req("GET", "/api/users", [?AUTH])),
	?assertMatch({200, _, _}, req("GET", "/api/users", [{"authorization", "bearer " ++ ?TOKEN}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt"))
.

cors()
->
	Preflight = [
		{"Origin", "http://app.example"},
		{"Access-Control-Request-Method", "POST"},
		{"Access-Control-Request-Headers", "authorization, content-type"}],
	{204, Pre, _} = req("OPTIONS", "/api/users", Preflight),
	?assertEqual(<<"http://app.example">>, header("access-control-allow-origin", Pre)),
	?assertEqual(<<"authorization, content-type">>, header("access-control-allow-headers", Pre)),
	{200, Allowed, _} = req("GET", "/api/users", [?AUTH, {"Origin", "http://app.example"}]),
	?assertEqual(<<"http://app.example">>, header("access-control-allow-origin", Allowed)),
	{200, Other, _} = req("GET", "/page.txt", [{"Origin", "http://evil.example"}]),
	?assertEqual(undefined, header("access-control-allow-origin", Other))
.

users()
->
	{201, Created, Body} = req("POST", "/api/users", [?AUTH, ?JSON], <<"{\"name\":\"Ada\"}">>),
	#{<<"id">> := Id} = json:decode(Body),
	Location = iolist_to_binary(["/api/users/", integer_to_binary(Id)]),
	?assertEqual(Location, header("location", Created)),
	?assertMatch({200, _, _}, req("GET", binary_to_list(Location), [?AUTH])),
	?assertMatch({200, _, _}, req("PATCH", binary_to_list(Location), [?AUTH, ?JSON], <<"{\"email\":\"a@b.c\"}">>)),
	?assertMatch({422, _, _}, req("POST", "/api/users", [?AUTH, ?JSON], <<"{\"name\":5}">>)),
	?assertMatch({400, _, _}, req("GET", "/api/users/abc", [?AUTH])),
	?assertMatch({204, _, <<>>}, req("DELETE", binary_to_list(Location), [?AUTH])),
	?assertMatch({404, _, _}, req("GET", binary_to_list(Location), [?AUTH]))
.

chunked()
->
	Body = <<"9\r\n{\"name\":\"\r\n6\r\nChunk\"\r\n1\r\n}\r\n0\r\n\r\n">>,
	{201, _, Created} = req("POST", "/api/users", [?AUTH, ?JSON, {"Transfer-Encoding", "chunked"}], Body),
	?assertMatch(#{<<"name">> := <<"Chunk">>}, json:decode(Created))
.

bodies()
->
	Big = binary:copy(<<"x">>, 1100000),
	?assertMatch({413, _, _}, req("POST", "/t/items", [?JSON], Big)),
	Post = <<"POST /t/items HTTP/1.1\r\nHost: x\r\n">>,
	?assertMatch({501, _, _}, raw([Post, <<"Transfer-Encoding: gzip\r\nConnection: close\r\n\r\n">>])),
	?assertMatch({400, _, _}, raw([Post, <<"Transfer-Encoding: chunked\r\nContent-Length: 1\r\n\r\nx">>]))
.

host_and_expect()
->
	?assertMatch({400, _, _}, raw(<<"GET / HTTP/1.1\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({400, _, _}, raw(<<"GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({200, _, _}, raw(<<"GET / HTTP/1.0\r\n\r\n">>)),
	?assertMatch({417, _, _}, raw(<<"GET / HTTP/1.1\r\nHost: x\r\nExpect: nope\r\nConnection: close\r\n\r\n">>)),
	%% A Host must be a host, with maybe a port; empty is allowed.
	[?assertMatch({400, _, _}, get_with_host(Host)) || Host <- ["a b", "a/b", "a@b", "[::1", "a:b"]],
	[?assertMatch({200, _, _}, get_with_host(Host)) || Host <- ["", "a.test", "a.test:80", "[::1]:80", "127.0.0.1"]],
	%% 100-continue: sent despite blanks around it, never to HTTP/1.0.
	Body = <<"Content-Length: 2\r\nConnection: close\r\n\r\nhi">>,
	?assertMatch({100, _, _}, raw([<<"POST /t/x HTTP/1.1\r\nHost: x\r\nExpect: 100-continue \r\n">>, Body])),
	?assertMatch({200, _, _}, raw([<<"POST /t/x HTTP/1.0\r\nExpect: 100-continue\r\n">>, Body]))
.

get_with_host(Host) -> raw([<<"GET / HTTP/1.1\r\nHost: ">>, Host, <<"\r\nConnection: close\r\n\r\n">>]).

%% Field values may not hold CR, LF or NUL, a folded line included; blanks
%% around a value aren't part of it. HTTP/1.x only, a later 1.x read as
%% 1.1. One empty line before a request is skipped. Methods twbs doesn't
%% know get 501, OPTIONS * the server's, and absolute-form names the host.
message_rules()
->
	Get = <<"GET /t/headers HTTP/1.1\r\nHost: x\r\nConnection: close\r\n">>,
	BadValues = [<<"X: one\r\n two">>, <<"X: a\rb">>, <<"X: a", 0, "b">>],
	[?assertMatch({400, _, _}, raw([Get, Value, <<"\r\n\r\n">>])) || Value <- BadValues],
	{200, _, Echo} = raw([Get, <<"X-Blank:   padded\t \r\n\r\n">>]),
	?assertMatch(#{<<"x-blank">> := <<"padded">>}, json:decode(Echo)),
	?assertMatch({505, _, _}, raw(<<"GET / HTTP/2.0\r\nHost: x\r\n\r\n">>)),
	?assertMatch({505, _, _}, raw(<<"GET /\r\n\r\n">>)),
	%% HTTP/1.2 keeps the connection open, as HTTP/1.1 does.
	Sock = twbs_test_lib:open(),
	ok = gen_tcp:send(Sock, <<"GET / HTTP/1.2\r\nHost: x\r\n\r\n">>),
	{200, Later, _} = twbs_test_lib:recv_response(Sock),
	ok = gen_tcp:close(Sock),
	?assertEqual(<<"keep-alive">>, header("connection", Later)),
	?assertMatch({400, _, _}, raw(<<"GET / HTTP/1.2\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({200, _, _}, raw(<<"\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({400, _, _}, raw(<<"\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>)),
	%% 405 for methods HTTP defines, 501 for others.
	?assertMatch({405, _, _}, raw(<<"DELETE / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({501, _, _}, raw(<<"BREW / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({501, _, _}, raw(<<"get / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>)),
	?assertMatch({501, _, _}, raw(<<"CONNECT x:443 HTTP/1.1\r\nHost: x:443\r\nConnection: close\r\n\r\n">>)),
	{200, Options, <<>>} = raw(<<"OPTIONS * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>),
	?assertNotEqual(undefined, header("allow", Options)),
	?assertMatch({400, _, _}, raw(<<"GET * HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>)),
	Absolute = <<"GET http://a.test:81/t/headers HTTP/1.1\r\nHost: b.test\r\nConnection: close\r\n\r\n">>,
	{200, _, Seen} = raw(Absolute),
	?assertMatch(#{<<"host">> := <<"a.test:81">>}, json:decode(Seen)),
	%% HTTP/1.0 has no Transfer-Encoding: its framing can't be trusted.
	Chunked10 = <<"POST /t/x HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n">>,
	?assertMatch({400, _, _}, raw(Chunked10))
.

%% Content-Length, Transfer-Encoding and Connection are twbs's; a
%% handler's Connection: close still closes. A 205 has no content.
handler_framing()
->
	{200, Headers, Body} = raw(<<"GET /t/framing HTTP/1.1\r\nHost: x\r\n\r\n">>),
	?assertEqual(<<"hello">>, Body),
	Names = [<<"content-length">>, <<"transfer-encoding">>, <<"connection">>, <<"date">>],
	?assertEqual([1, 0, 1, 1], [length([Name || {Key, _} <- Headers, Key =:= Name]) || Name <- Names]),
	?assertEqual(<<"5">>, header("content-length", Headers)),
	?assertEqual(<<"close">>, header("connection", Headers)),
	?assertEqual(<<"Thu, 01 Jan 2026 00:00:00 GMT">>, header("date", Headers)),
	{205, Reset, <<>>} = req("GET", "/t/reset"),
	?assertEqual(<<"0">>, header("content-length", Reset))
.

%% If-Match (strong comparison), else If-Unmodified-Since, fail with 412
%% before If-None-Match and If-Modified-Since are looked at.
preconditions()
->
	{200, Headers, _} = req("GET", "/page.txt"),
	ETag = header("etag", Headers),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"If-Match", ETag}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"If-Match", ["\"other\", ", ETag]}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"If-Match", "*"}])),
	?assertMatch({412, _, _}, req("GET", "/page.txt", [{"If-Match", "\"other\""}])),
	?assertMatch({412, _, _}, req("GET", "/page.txt", [{"If-Match", [<<"W/">>, ETag]}])),
	?assertMatch({412, _, _}, req("GET", "/page.txt", [{"If-Match", "\"other\""}, {"If-None-Match", ETag}])),
	LongAgo = {"If-Unmodified-Since", "Sat, 01 Jan 2000 00:00:00 GMT"},
	?assertMatch({412, _, _}, req("GET", "/page.txt", [LongAgo])),
	%% If-Match present: If-Unmodified-Since is ignored.
	?assertMatch({200, _, _}, req("GET", "/page.txt", [LongAgo, {"If-Match", ETag}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"If-Unmodified-Since", "Fri, 31 Dec 2100 00:00:00 GMT"}])),
	?assertMatch({200, _, _}, req("GET", "/page.txt", [{"If-Unmodified-Since", "not a date"}]))
.

%% All three date forms (RFC 9110, 5.6.7); a two-digit year more than 50
%% years ahead is in the past century.
http_dates_test()
->
	Sunday = {ok, 784111777},
	?assertEqual(Sunday, twbs_http:parse_http_date(<<"Sun, 06 Nov 1994 08:49:37 GMT">>)),
	?assertEqual(Sunday, twbs_http:parse_http_date(<<"Sunday, 06-Nov-94 08:49:37 GMT">>)),
	?assertEqual(Sunday, twbs_http:parse_http_date(<<"Sun Nov  6 08:49:37 1994">>)),
	{{Year, _, _}, _} = calendar:universal_time(),
	Soon = integer_to_binary((Year + 10) rem 100),
	{ok, Later} = twbs_http:parse_http_date(<<"Monday, 01-Jan-", Soon/binary, " 00:00:00 GMT">>),
	?assert(Later > erlang:system_time(second)),
	Bad = [
		<<"Sun, 31 Feb 1994 08:49:37 GMT">>,
		<<"Sun, 06 Nov 1994 25:49:37 GMT">>,
		<<"Sun, 06 Foo 1994 08:49:37 GMT">>,
		<<"yesterday">>],
	[?assertEqual(error, twbs_http:parse_http_date(Date)) || Date <- Bad],
	?assertEqual(error, twbs_http:parse_http_date(undefined))
.

keep_alive()
->
	Sock = twbs_test_lib:open(),
	ok = twbs_test_lib:send_req(Sock, "GET", "/", []),
	?assertMatch({200, _, _}, twbs_test_lib:recv_response(Sock)),
	ok = twbs_test_lib:send_req(Sock, "GET", "/page.txt", []),
	?assertMatch({200, _, _}, twbs_test_lib:recv_response(Sock)),
	gen_tcp:close(Sock)
.

%% A head that arrives at once is parsed from one read, and what was read
%% past it is kept: bodies, pipelined requests and a WebSocket frame sent
%% right behind its handshake all arrive whole. A head sent in pieces works
%% too, and a line too long to wait for gets 414 or 431, not a reset.
reads()
->
	Upload = <<"POST /t/upload HTTP/1.1\r\nHost: x\r\n">>,
	Pipelined = [
		<<"GET /t/a HTTP/1.1\r\nHost: x\r\n\r\n">>,
		Upload, <<"Content-Length: 7\r\n\r\nabcdefg">>,
		Upload, <<"Transfer-Encoding: chunked\r\n\r\n4\r\nabcd\r\n5\r\nefghi\r\n0\r\n\r\n">>,
		<<"GET /t/d HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n">>],
	Answers = [json:decode(Body) || {200, Body} <- responses(exchange(Pipelined))],
	?assertMatch([
		#{<<"route">> := [<<"a">>]},
		#{<<"body_size">> := 7},
		#{<<"body_size">> := 9},
		#{<<"route">> := [<<"d">>]}], Answers),
	Sock = connect(),
	send_slowly(Sock, <<"GET /t/e HTTP/1.1\r\nHost: x\r\nX-Pad: abcdefghij\r\nConnection: close\r\n\r\n">>),
	?assertMatch([{200, _}], responses(recv_until(Sock, closed, <<>>))),
	Upgrade = [
		<<"GET /t/ws HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n">>,
		<<"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n">>],
	Ws = connect(),
	%% A text frame "early", masked with zeros; the server echoes it unmasked.
	ok = gen_tcp:send(Ws, [Upgrade, <<1:1, 0:3, 1:4, 1:1, 5:7, 0:32, "early">>]),
	?assertNotEqual(nomatch, binary:match(recv_until(Ws, <<129, 5, "early">>, <<>>), <<129, 5, "early">>)),
	ok = gen_tcp:close(Ws),
	Long = binary:copy(<<"a">>, 200000),
	?assertMatch({414, _, _}, raw([<<"GET /">>, Long, <<" HTTP/1.1\r\nHost: x\r\n\r\n">>])),
	?assertMatch({431, _, _}, raw([<<"GET / HTTP/1.1\r\nHost: x\r\nX: ">>, Long, <<"\r\n\r\n">>]))
.

connect()
->
	{ok, Sock} = gen_tcp:connect("localhost", twbs_test_lib:port(), [binary, {active, false}, {nodelay, true}]),
	Sock
.

%% Sends Data and reads until the server closes.
exchange(Data)
->
	Sock = connect(),
	ok = gen_tcp:send(Sock, Data),
	recv_until(Sock, closed, <<>>)
.

%% Reads until Wanted has arrived, or the connection closes.
recv_until(Sock, Wanted, Acc)
->
	case is_binary(Wanted) andalso binary:match(Acc, Wanted) =/= nomatch of
		true -> Acc;
		false
		->
			case gen_tcp:recv(Sock, 0, 5000) of
				{ok, Data} -> recv_until(Sock, Wanted, <<Acc/binary, Data/binary>>);
				{error, _} -> Acc
			end
	end
.

%% Six bytes at a time, with a pause between.
send_slowly(Sock, <<Piece:6/binary, Rest/binary>>)
->
	ok = gen_tcp:send(Sock, Piece),
	timer:sleep(5),
	send_slowly(Sock, Rest)
;
send_slowly(Sock, Last) -> ok = gen_tcp:send(Sock, Last).

%% The responses in what a connection received, as {Status, Body}.
responses(<<>>) -> [];
responses(Data)
->
	[Head, Rest] = binary:split(Data, <<"\r\n\r\n">>),
	<<"HTTP/1.1 ", Code:3/binary, _/binary>> = Head,
	{match, [Length]} = re:run(Head, "\r\ncontent-length: *([0-9]+)", [caseless, {capture, all_but_first, binary}]),
	Size = binary_to_integer(Length),
	<<Body:Size/binary, Next/binary>> = Rest,
	[{binary_to_integer(Code), Body} | responses(Next)]
.

json_errors()
->
	{404, Headers, Body} = req("GET", "/nope", [{"Accept", "application/json"}]),
	?assertEqual(<<"application/json">>, header("content-type", Headers)),
	?assertMatch(#{<<"status">> := 404}, json:decode(Body))
.

openapi()
->
	{200, _, Body} = req("GET", "/openapi.json"),
	Spec = json:decode(Body),
	?assertMatch(#{<<"components">> := #{<<"securitySchemes">> := #{<<"bearerAuth">> := _}}}, Spec),
	#{<<"paths">> := #{<<"/api/users">> := #{<<"get">> := Get}, <<"/t/items">> := #{<<"get">> := Open}}} = Spec,
	?assertEqual([#{<<"bearerAuth">> => []}], maps:get(<<"security">>, Get)),
	?assertEqual(error, maps:find(<<"security">>, Open))
.

access_log(#{log := Log})
->
	_ = req("GET", "/page.txt", [{"User-Agent", "eunit"}]),
	ok = logger_std_h:filesync(twbs_access_log),
	{ok, Lines} = file:read_file(Log),
	?assertNotEqual(nomatch, binary:match(Lines, <<"127.0.0.1 http GET /page.txt 200 4400 ">>)),
	?assertNotEqual(nomatch, binary:match(Lines, <<"\"eunit\"">>)),
	%% A quote can't end the field early, and control characters are written
	%% as \xHH rather than sent to the terminal showing the log.
	_ = req("GET", "/page.txt", [{"User-Agent", <<"x\" 999 \"forged\e[31m">>}]),
	ok = logger_std_h:filesync(twbs_access_log),
	{ok, After} = file:read_file(Log),
	?assertNotEqual(nomatch, binary:match(After, <<"\"x\\\" 999 \\\"forged\\x1b[31m\"">>)),
	?assertEqual(nomatch, binary:match(After, <<27>>))
.

header_limits()
->
	Get = <<"GET / HTTP/1.1\r\nHost: x\r\n">>,
	Many = [filler_header(N) || N <- lists:seq(1, 40)],
	?assertMatch({431, _, _}, raw([Get, Many, <<"\r\n">>])),
	?assertMatch({431, _, _}, raw([Get, <<"X: ">>, binary:copy(<<"a">>, 40000), <<"\r\n\r\n">>])),
	?assertMatch({414, _, _}, raw([<<"GET /">>, binary:copy(<<"a">>, 40000), <<" HTTP/1.1\r\nHost: x\r\n\r\n">>])),
	?assertMatch({200, _, _}, req("GET", "/"))
.

%% "X-7: aaa...a" with 1000 a's.
filler_header(N) -> [<<"X-">>, integer_to_binary(N), <<": ">>, binary:copy(<<"a">>, 1000), <<"\r\n">>].

security_headers()
->
	{200, Headers, _} = req("GET", "/"),
	?assertEqual(<<"nosniff">>, header("x-content-type-options", Headers)),
	?assertEqual(<<"DENY">>, header("x-frame-options", Headers)),
	?assertEqual(<<"frame-ancestors 'none'">>, header("content-security-policy", Headers)),
	?assertEqual(<<"strict-origin-when-cross-origin">>, header("referrer-policy", Headers)),
	?assertEqual(undefined, header("strict-transport-security", Headers)),
	{404, Errors, _} = req("GET", "/nope"),
	?assertEqual(<<"nosniff">>, header("x-content-type-options", Errors)),
	%% A handler's own value wins, and isn't sent twice.
	{200, Own, _} = req("GET", "/t/frame"),
	?assertEqual([<<"SAMEORIGIN">>], [Value || {<<"x-frame-options">>, Value} <- Own])
.

file_types()
->
	{200, Wasm, _} = req("GET", "/app.wasm"),
	?assertEqual(<<"application/wasm">>, header("content-type", Wasm)),
	{200, Font, _} = req("GET", "/font.woff2"),
	?assertEqual(<<"font/woff2">>, header("content-type", Font))
.

paging()
->
	{200, _, Before} = req("GET", "/api/users?limit=1000", [?AUTH]),
	Existing = length(json:decode(Before)),
	[{201, _, _} = req("POST", "/api/users", [?AUTH, ?JSON], <<"{\"name\":\"Page\"}">>) || _ <- lists:seq(1, 3)],
	Total = Existing + 3,
	{200, First, Page1} = req("GET", "/api/users?limit=2", [?AUTH]),
	?assertEqual(2, length(json:decode(Page1))),
	?assertEqual(integer_to_binary(Total), header("x-total-count", First)),
	?assertEqual(<<"</api/users?limit=2&offset=2>; rel=\"next\"">>, header("link", First)),
	Last = integer_to_list(Total - 1),
	{200, LastHeaders, Page2} = req("GET", "/api/users?limit=2&offset=" ++ Last, [?AUTH]),
	?assertEqual(1, length(json:decode(Page2))),
	?assertEqual(undefined, header("link", LastHeaders)),
	?assertMatch({400, _, _}, req("GET", "/api/users?limit=0", [?AUTH])),
	?assertMatch({400, _, _}, req("GET", "/api/users?limit=5000", [?AUTH]))
.

emails()
->
	{422, _, Body} = post_user(<<"{\"name\":\"Ada\",\"email\":\"not-an-address\"}">>),
	#{<<"details">> := [Detail]} = json:decode(Body),
	Expected = #{<<"in">> => <<"body">>, <<"field">> => <<"/email">>, <<"message">> => <<"must be a valid email">>},
	?assertEqual(Expected, Detail),
	?assertMatch({201, _, _}, post_user(<<"{\"name\":\"Ada\",\"email\":\"ada@example.com\"}">>)),
	?assertMatch({201, _, _}, post_user(<<"{\"name\":\"Ada\",\"email\":null}">>))
.

post_user(Body) -> req("POST", "/api/users", [?AUTH, ?JSON], Body).

%% Characters, not bytes: 100 two-byte letters still fit. The validator
%% catches a long name before users_api does.
long_names()
->
	Name = long_name(100),
	?assertMatch({201, _, _}, post_user(iolist_to_binary(["{\"name\":\"", Name, "\"}"]))),
	{422, _, Body} = post_user(iolist_to_binary(["{\"name\":\"", long_name(101), "\"}"])),
	?assertMatch(#{<<"details">> := [#{<<"field">> := <<"/name">>}]}, json:decode(Body))
.

long_name(Length) -> binary:copy(<<"é"/utf8>>, Length).

%% In any case; changing a user to its own email is fine.
unique_emails()
->
	{201, _, Grace} = post_user(<<"{\"name\":\"Grace\",\"email\":\"grace@example.com\"}">>),
	#{<<"id">> := GraceId} = json:decode(Grace),
	{409, _, Body} = post_user(<<"{\"name\":\"Copy\",\"email\":\"GRACE@example.com\"}">>),
	?assertEqual(#{<<"error">> => <<"email is already in use">>}, json:decode(Body)),
	{201, _, Other} = post_user(<<"{\"name\":\"Other\",\"email\":\"other@example.com\"}">>),
	#{<<"id">> := OtherId} = json:decode(Other),
	OtherPath = "/api/users/" ++ integer_to_list(OtherId),
	GracePath = "/api/users/" ++ integer_to_list(GraceId),
	Taken = <<"{\"email\":\"grace@EXAMPLE.com\"}">>,
	?assertMatch({409, _, _}, req("PATCH", OtherPath, [?AUTH, ?JSON], Taken)),
	Replace = <<"{\"name\":\"O\",\"email\":\"grace@example.com\"}">>,
	?assertMatch({409, _, _}, req("PUT", OtherPath, [?AUTH, ?JSON], Replace)),
	?assertMatch({200, _, _}, req("PATCH", GracePath, [?AUTH, ?JSON], Taken)),
	%% Once Grace is gone, the address is free again.
	?assertMatch({204, _, _}, req("DELETE", GracePath, [?AUTH])),
	?assertMatch({200, _, _}, req("PATCH", OtherPath, [?AUTH, ?JSON], Taken))
.

%% Half the PATCHes change the name, half the email, all at once. Each
%% must keep the other's change.
concurrent_patches()
->
	{201, _, Created} = req("POST", "/api/users", [?AUTH, ?JSON], <<"{\"name\":\"Start\"}">>),
	#{<<"id">> := Id} = json:decode(Created),
	Path = "/api/users/" ++ integer_to_list(Id),
	Bodies = [patch_body(N) || N <- lists:seq(1, 20)],
	_ = [twbs_test_lib:async(patched, "PATCH", Path, [?AUTH, ?JSON], Body) || Body <- Bodies],
	Statuses = [twbs_test_lib:await(patched, 10000) || _ <- Bodies],
	?assertEqual(lists:duplicate(20, 200), Statuses),
	{200, _, Final} = req("GET", Path, [?AUTH]),
	#{<<"name">> := Name, <<"email">> := Email} = json:decode(Final),
	?assertNotEqual(<<"Start">>, Name),
	?assertNotEqual(null, Email)
.

patch_body(N) when N rem 2 =:= 0 -> iolist_to_binary(["{\"name\":\"Name", integer_to_list(N), "\"}"]);
patch_body(N) -> iolist_to_binary(["{\"email\":\"e", integer_to_list(N), "@example.com\"}"]).

folder_slash()
->
	{301, Headers, <<>>} = req("GET", "/guide"),
	?assertEqual(<<"/guide/">>, header("location", Headers)),
	{301, WithQuery, <<>>} = req("GET", "/guide?x=1"),
	?assertEqual(<<"/guide/?x=1">>, header("location", WithQuery)),
	?assertMatch({200, _, <<"<a href=\"page.html\">page</a>">>}, req("GET", "/guide/")),
	?assertMatch({200, _, _}, req("GET", "/page.txt"))
.

docs_integrity()
->
	{200, _, Page} = req("GET", "/docs"),
	?assertEqual(2, length(binary:matches(Page, <<" integrity=\"sha256-">>))),
	?assertEqual(2, length(binary:matches(Page, <<"crossorigin=\"anonymous\"">>)))
.
