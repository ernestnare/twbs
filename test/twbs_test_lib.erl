-module(twbs_test_lib).

%% Helpers shared by the twbs test suites: a small HTTP client that speaks
%% to the server over raw sockets (so tests control every header), temp
%% folders, and test certificates.

-export([port/0, tls_port/0, tmp_dir/0, write_file/3, make_certs/1,
         req/2, req/3, req/4, raw/1, ssl_req/2, header/2,
         open/0, send_req/4, recv_response/1, async/5, await/2,
         ws_open/2, ws_send/3, ws_recv/1,
         capture_logs/0, stop_capture/0, logged/2, form/1]).

%% The logger handler callback for capture_logs/0.
-export([log/2]).

%% Started by async/5 through ?MODULE; not for use from outside.
-export([async_request/6]).

-define(PORT, 8099).
-define(TLS_PORT, 8499).
-define(TIMEOUT, 5000).

port() -> ?PORT.

tls_port() -> ?TLS_PORT.

%% A new empty folder under the system's temp folder. The time is in the
%% name because unique_integer starts over in every VM.
tmp_dir()
->
	Base = os:getenv("TEMP", os:getenv("TMPDIR", "/tmp")),
	Name = io_lib:format("twbs_test_~B_~B", [os:system_time(microsecond), erlang:unique_integer([positive])]),
	Dir = filename:join(Base, lists:flatten(Name)),
	ok = filelib:ensure_dir(filename:join(Dir, "x")),
	Dir
.

write_file(Dir, Name, Data)
->
	File = filename:join(Dir, Name),
	ok = filelib:ensure_dir(File),
	ok = file:write_file(File, Data),
	File
.

%% A self-signed chain made by public_key, written as PEM files.
%% Returns #{certfile, keyfile, cacertfile}. P-256 keys and SHA-256
%% signatures: the defaults of pkix_test_data are older than what TLS in
%% OTP 28 accepts.
make_certs(Dir)
->
	CertOpts = [{key, {namedCurve, secp256r1}}, {digest, sha256}],
	Data = public_key:pkix_test_data(#{
		server_chain => #{root => CertOpts, intermediates => [CertOpts], peer => CertOpts},
		client_chain => #{root => CertOpts, intermediates => [CertOpts], peer => CertOpts}}),
	#{server_config := Server} = Data,
	{cert, Cert} = lists:keyfind(cert, 1, Server),
	{key, {KeyType, Key}} = lists:keyfind(key, 1, Server),
	{cacerts, CaCerts} = lists:keyfind(cacerts, 1, Server),
	#{
		certfile => write_file(Dir, "cert.pem", public_key:pem_encode([{'Certificate', Cert, not_encrypted}])),
		keyfile => write_file(Dir, "key.pem", public_key:pem_encode([{KeyType, Key, not_encrypted}])),
		cacertfile => write_file(Dir, "chain.pem", public_key:pem_encode([certificate(Ca) || Ca <- CaCerts]))}
.

certificate(Der) -> {'Certificate', Der, not_encrypted}.

%% ---------------------------------------------------------------------
%% Requests on a new connection, closed after the response.
%% Return {Status, Headers, Body}, header names in lower case.
%% ---------------------------------------------------------------------

req(Method, Path) -> req(Method, Path, [], <<>>).

req(Method, Path, Headers) -> req(Method, Path, Headers, <<>>).

req(Method, Path, Headers, Body)
->
	raw([request_head(Method, Path, [{"Connection", "close"} | Headers], Body), Body])
.

%% Exactly the bytes given, then whatever comes back until the server
%% closes the connection.
raw(Data)
->
	{ok, Sock} = gen_tcp:connect("localhost", ?PORT, [binary, {active, false}]),
	ok = gen_tcp:send(Sock, Data),
	Response = recv_all(Sock, <<>>),
	_ = gen_tcp:close(Sock),
	parse(Response)
.

%% A GET over TLS. Opts go to ssl:connect/3.
ssl_req(Path, Opts)
->
	{ok, Sock} = ssl:connect("localhost", ?TLS_PORT, [binary, {active, false} | Opts], ?TIMEOUT),
	ok = ssl:send(Sock, request_head("GET", Path, [{"Connection", "close"}], <<>>)),
	Response = ssl_recv_all(Sock, <<>>),
	_ = ssl:close(Sock),
	parse(Response)
.

header(Name, Headers)
->
	case lists:keyfind(string:lowercase(unicode:characters_to_binary(Name)), 1, Headers) of
		{_, Value} -> Value;
		false -> undefined
	end
.

%% ---------------------------------------------------------------------
%% Kept-alive connections: open/0, then send_req/4 and recv_response/1
%% as often as needed.
%% ---------------------------------------------------------------------

open()
->
	{ok, Sock} = gen_tcp:connect("localhost", ?PORT, [binary, {active, false}]),
	Sock
.

send_req(Sock, Method, Path, Headers) -> gen_tcp:send(Sock, request_head(Method, Path, Headers, <<>>)).

%% One response: the head, then Content-Length bytes of body.
recv_response(Sock)
->
	case recv_head(Sock, <<>>) of
		{ok, Head, Rest}
		->
			{Status, Headers, _} = parse(<<Head/binary, "\r\n\r\n">>),
			Length = binary_to_integer(default(header("content-length", Headers), <<"0">>)),
			{ok, Body} = recv_exact(Sock, Rest, Length),
			{Status, Headers, Body};
		Error -> Error
	end
.

%% ---------------------------------------------------------------------

request_head(Method, Path, Headers, Body)
->
	Names = [string:lowercase(unicode:characters_to_binary(Name)) || {Name, _} <- Headers],
	Host = case lists:member(<<"host">>, Names) of
		true -> [];
		false -> [{"Host", "localhost"}]
	end,
	Framed = lists:member(<<"content-length">>, Names) orelse lists:member(<<"transfer-encoding">>, Names),
	Length = case Body =/= <<>> andalso not Framed of
		true -> [{"Content-Length", integer_to_list(iolist_size(Body))}];
		false -> []
	end,
	Lines = [[Name, ": ", Value, "\r\n"] || {Name, Value} <- Host ++ Length ++ Headers],
	[Method, " ", Path, " HTTP/1.1\r\n", Lines, "\r\n"]
.

parse(Response)
->
	case binary:split(Response, <<"\r\n\r\n">>) of
		[Head, Body] -> parse_head(Head, Body);
		[_] -> {closed, [], Response}
	end
.

parse_head(Head, Body)
->
	[StatusLine | Lines] = binary:split(Head, <<"\r\n">>, [global]),
	[_Version, Code | _] = binary:split(StatusLine, <<" ">>, [global]),
	Headers = [header_pair(Line) || Line <- Lines, Line =/= <<>>],
	{binary_to_integer(Code), Headers, Body}
.

header_pair(Line)
->
	[Name, Value] = binary:split(Line, <<":">>),
	{string:lowercase(Name), string:trim(Value)}
.

recv_all(Sock, Acc)
->
	case gen_tcp:recv(Sock, 0, ?TIMEOUT) of
		{ok, Data} -> recv_all(Sock, <<Acc/binary, Data/binary>>);
		{error, _} -> Acc
	end
.

ssl_recv_all(Sock, Acc)
->
	case ssl:recv(Sock, 0, ?TIMEOUT) of
		{ok, Data} -> ssl_recv_all(Sock, <<Acc/binary, Data/binary>>);
		{error, _} -> Acc
	end
.

recv_head(Sock, Acc)
->
	case binary:split(Acc, <<"\r\n\r\n">>) of
		[Head, Rest] -> {ok, Head, Rest};
		[_]
		->
			case gen_tcp:recv(Sock, 0, ?TIMEOUT) of
				{ok, Data} -> recv_head(Sock, <<Acc/binary, Data/binary>>);
				Error -> Error
			end
	end
.

recv_exact(_Sock, Acc, Length) when byte_size(Acc) >= Length -> {ok, Acc};
recv_exact(Sock, Acc, Length)
->
	case gen_tcp:recv(Sock, 0, ?TIMEOUT) of
		{ok, Data} -> recv_exact(Sock, <<Acc/binary, Data/binary>>, Length);
		Error -> Error
	end
.

%% ---------------------------------------------------------------------
%% A request from another process, for tests that need one running while
%% they do something else: async/5 starts it, await/2 gets its status
%% (or closed when the server hung up without an answer).
%% ---------------------------------------------------------------------

async(Tag, Method, Path, Headers, Body) -> spawn(?MODULE, async_request, [self(), Tag, Method, Path, Headers, Body]).

async_request(Parent, Tag, Method, Path, Headers, Body)
->
	{Status, _, _} = req(Method, Path, Headers, Body),
	Parent ! {Tag, Status}
.

await(Tag, Timeout)
->
	receive
		{Tag, Status} -> Status
	after Timeout -> timeout
	end
.

default(undefined, Default) -> Default;
default(Value, _Default) -> Value.

%% ---------------------------------------------------------------------
%% A WebSocket client: ws_open/2 does the handshake and returns {Status,
%% Headers, Sock}; ws_send/3 sends one masked frame, ws_recv/1 reads one
%% frame as {Opcode, Payload} (or closed).
%% ---------------------------------------------------------------------

ws_open(Path, Headers)
->
	Sock = open(),
	Handshake = [
		{"Connection", "Upgrade"},
		{"Upgrade", "websocket"},
		{"Sec-WebSocket-Version", "13"},
		{"Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="}],
	ok = send_req(Sock, "GET", Path, Handshake ++ Headers),
	{ok, Head, Rest} = recv_head(Sock, <<>>),
	{Status, RespHeaders, _} = parse(<<Head/binary, "\r\n\r\n">>),
	put({ws_buffer, Sock}, Rest),
	{Status, RespHeaders, Sock}
.

ws_send(Sock, Op, Payload)
->
	Mask = crypto:strong_rand_bytes(4),
	Data = iolist_to_binary(Payload),
	Size = byte_size(Data),
	Length = case Size of
		_ when Size < 126 -> <<1:1, Size:7>>;
		_ when Size < 65536 -> <<1:1, 126:7, Size:16>>;
		_ -> <<1:1, 127:7, Size:64>>
	end,
	Masked = crypto:exor(Data, binary:part(binary:copy(Mask, Size div 4 + 1), 0, Size)),
	gen_tcp:send(Sock, [<<1:1, 0:3, Op:4>>, Length, Mask, Masked])
.

ws_recv(Sock)
->
	Buffer = default(get({ws_buffer, Sock}), <<>>),
	case ws_frame(Buffer) of
		{Op, Payload, Rest}
		->
			put({ws_buffer, Sock}, Rest),
			{Op, Payload};
		more
		->
			case gen_tcp:recv(Sock, 0, ?TIMEOUT) of
				{ok, Data}
				->
					put({ws_buffer, Sock}, <<Buffer/binary, Data/binary>>),
					ws_recv(Sock);
				{error, _} -> closed
			end
	end
.

ws_frame(<<_:4, Op:4, 0:1, 126:7, Len:16, Payload:Len/binary, Rest/binary>>) -> {Op, Payload, Rest};
ws_frame(<<_:4, Op:4, 0:1, 127:7, Len:64, Payload:Len/binary, Rest/binary>>) -> {Op, Payload, Rest};
ws_frame(<<_:4, Op:4, 0:1, Len:7, Payload:Len/binary, Rest/binary>>) when Len < 126 -> {Op, Payload, Rest};
ws_frame(_Buffer) -> more.

%% ---------------------------------------------------------------------
%% Form data
%% ---------------------------------------------------------------------

%% [{Name, FileName | none, Data}] as multipart/form-data with boundary XyZ.
form(Fields) -> iolist_to_binary([[form_part(Field) || Field <- Fields], "--XyZ--\r\n"]).

form_part({Name, none, Data}) -> ["--XyZ\r\nContent-Disposition: form-data; name=\"", Name, "\"\r\n\r\n", Data, "\r\n"];
form_part({Name, FileName, Data})
->
	Disposition = ["Content-Disposition: form-data; name=\"", Name, "\"; filename=\"", FileName, "\"\r\n"],
	["--XyZ\r\n", Disposition, "Content-Type: application/octet-stream\r\n\r\n", Data, "\r\n"]
.

%% ---------------------------------------------------------------------
%% Log capture: capture_logs/0 sends every logger event to the calling
%% process until stop_capture/0; logged/2 waits for one whose text has
%% the given part in it.
%% ---------------------------------------------------------------------

capture_logs() -> logger:add_handler(twbs_test_capture, ?MODULE, #{config => #{pid => self()}}).

stop_capture() -> logger:remove_handler(twbs_test_capture).

log(#{level := Level, msg := Msg}, #{config := #{pid := Pid}}) -> Pid ! {logged, Level, text(Msg)}.

text({string, String}) -> unicode:characters_to_binary(String);
text({report, Report}) -> iolist_to_binary(io_lib:format("~p", [Report]));
text({Format, Args}) -> unicode:characters_to_binary(io_lib:format(Format, Args)).

%% {Level, Text} of the first event mentioning Part, or timeout.
logged(Part, Timeout)
->
	receive
		{logged, Level, Text}
		->
			case binary:match(Text, Part) of
				nomatch -> logged(Part, Timeout);
				_ -> {Level, Text}
			end
	after Timeout -> timeout
	end
.
