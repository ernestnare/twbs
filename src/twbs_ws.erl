-module(twbs_ws).

-moduledoc """
WebSockets (RFC 6455) for twbs handlers. A handler takes a connection
over by returning what `upgrade/3,4` gives it:

```erlang
handle(Req = #{path_info := [<<"chat">>]}) -> twbs_ws:upgrade(Req, chat_ws, []).
```

The connection's process then runs the callback module (here chat_ws):

```text
init(Arg) -> Result
handle_frame({text, Binary} | {binary, Binary}, State) -> Result
handle_info(Message, State) -> Result       every other Erlang message
terminate(Reason, State)                    optional
```

Result is {ok, State}, {reply, Frames, State} or {stop, State}, Frames
one or a list of {text, iodata()} and {binary, iodata()}. Other processes
talk to the client by sending the connection process (self() in `init/1`)
a message that `handle_info/2` turns into a reply.

## Options (upgrade/4)

```text
max_frame     => 1048576   bytes in one message, fragments together; more closes with 1009.
                           Each fragment counts 64 bytes on top of its payload
ping_interval => 30000     ms between pings; a client silent for two in a row is dropped
origins       => same_host   which Origin a browser's handshake may carry:
                 same_host     the page must come from the host it connects to
                 ["https://app.example.com"]   just these
                 any           every one; only for sockets that don't rely on
                               cookies, as any site could open them as the user
Clients other than browsers send no Origin and are let in either way.
```

Browsers can't add an Authorization header to a WebSocket, so a route
under an auth prefix can only be reached by other clients.
""".

-export([upgrade/3, upgrade/4, run/4]).

-export_type([frame/0, options/0]).

-type frame() :: {text, iodata()} | {binary, iodata()}.
-type result() :: {ok, term()} | {reply, frame() | [frame()], term()} | {stop, term()}.
-type options() :: #{
	max_frame => pos_integer(),
	ping_interval => pos_integer(),
	origins => same_host | any | [iodata()]}.

-doc "Called once the handshake is done, with the Arg given to `upgrade/3,4`.".
-callback init(Arg :: term()) -> result().
-doc "A text or binary message from the client, its fragments joined.".
-callback handle_frame({text | binary, binary()}, State :: term()) -> result().
-doc "Any other Erlang message to the connection process.".
-callback handle_info(Message :: term(), State :: term()) -> result().
-doc "Optional: called when the connection ends, for any reason.".
-callback terminate(Reason :: term(), State :: term()) -> term().
-optional_callbacks([terminate/2]).

-define(GUID, <<"258EAFA5-E914-47DA-95CA-C5AB0DC85B11">>).
-define(DEFAULTS, #{max_frame => 1048576, ping_interval => 30000, origins => same_host}).
-define(CLOSE_WAIT, 1000).           % ms to wait for the client's close frame
-define(FRAGMENT_COST, 64).          % bytes each fragment counts toward max_frame, besides its payload
-define(LOG, #{domain => [twbs]}).

%% Opcodes
-define(CONTINUATION, 0).
-define(TEXT, 1).
-define(BINARY, 2).
-define(CLOSE, 8).
-define(PING, 9).
-define(PONG, 10).

-record(ws, {
	conn :: {gen_tcp, inet:socket()} | {ssl, ssl:sslsocket()},
	module :: module(),
	state :: term(),
	max_frame :: pos_integer(),
	ping_interval :: pos_integer(),
	buffer = <<>> :: binary(),
	%% A message arriving in fragments: {text | binary, Parts reversed, Size}.
	message = none :: none | {text | binary, [binary()], non_neg_integer()},
	seen = true :: boolean(),
	sent = 0 :: non_neg_integer()}).

%% ---------------------------------------------------------------------
%% The handshake, answered by the handler
%% ---------------------------------------------------------------------

-doc "As `upgrade/4`, with the default options.".
-spec upgrade(twbs:request(), module(), term()) -> twbs:response().
upgrade(Req, Module, Arg) -> upgrade(Req, Module, Arg, #{}).

-doc """
The answer that turns the request into a WebSocket, run by Module with
Arg (see the options above). A request that isn't a WebSocket
handshake gets 400, or 426 for a version other than 13, and one from
an Origin the origins option doesn't allow gets 403.
""".
-spec upgrade(twbs:request(), module(), term(), options()) -> twbs:response().
upgrade(Req, Module, Arg, Opts)
->
	Full = maps:merge(?DEFAULTS, Opts),
	case check(Req, Full) of
		{ok, Key}
		->
			Accept = base64:encode(crypto:hash(sha, <<Key/binary, ?GUID/binary>>)),
			{101, [{"Upgrade", "websocket"}, {"Sec-WebSocket-Accept", Accept}], {websocket, Module, Arg, Full}};
		{error, 426}
		->
			{426, [{"Sec-WebSocket-Version", "13"}, {"Content-Type", "text/plain"}], <<"WebSocket version 13 only\n">>};
		{error, 403} -> {403, [{"Content-Type", "text/plain"}], <<"Origin not allowed\n">>};
		{error, Status} -> {Status, [{"Content-Type", "text/plain"}], <<"Not a WebSocket handshake\n">>}
	end
.

%% {ok, Key}, or {error, Status} for a request that isn't a handshake this
%% server can take.
check(Req = #{method := Method, headers := Headers}, #{origins := Origins})
->
	Key = header(<<"sec-websocket-key">>, Headers),
	Checks = [
		{400, Method =:= 'GET' andalso maps:get(version, Req, {1, 1}) >= {1, 1}},
		{400, lists:member(<<"upgrade">>, connection_tokens(Headers))},
		{400, twbs_text:lower(header(<<"upgrade">>, Headers)) =:= <<"websocket">>},
		{426, header(<<"sec-websocket-version">>, Headers) =:= <<"13">>},
		{403, origin_allowed(header(<<"origin">>, Headers), Origins, header(<<"host">>, Headers))},
		{400, key_ok(Key)}],
	case [Status || {Status, false} <- Checks] of
		[] -> {ok, Key};
		[Status | _] -> {error, Status}
	end
.

header(Name, Headers)
->
	case lists:keyfind(Name, 1, Headers) of
		{_, Value} -> Value;
		false -> <<>>
	end
.

%% Connection is a list of tokens, maybe spread over several headers.
connection_tokens(Headers)
->
	Values = [Value || {<<"connection">>, Value} <- Headers],
	[twbs_text:lower(twbs_text:trim(Token)) || Value <- Values, Token <- binary:split(Value, <<",">>, [global])]
.

%% Clients other than browsers send no Origin. A page on another site can
%% open a WebSocket here with the user's cookies, so by default its Origin
%% must name the host (and port) the request came to.
origin_allowed(_Origin, any, _Host) -> true;
origin_allowed(<<>>, _Origins, _Host) -> true;
origin_allowed(Origin, same_host, Host)
->
	case binary:split(twbs_text:lower(Origin), <<"://">>) of
		[_Scheme, Authority] -> Authority =:= twbs_text:lower(Host);
		_ -> false
	end
;
origin_allowed(Origin, Origins, _Host)
->
	lists:member(twbs_text:lower(Origin), [twbs_text:lower(Allowed) || Allowed <- Origins])
.

key_ok(Key)
->
	try
		byte_size(base64:decode(Key)) =:= 16
	catch
		_:_ -> false
	end
.

%% ---------------------------------------------------------------------
%% The connection, after twbs has sent the 101
%% ---------------------------------------------------------------------

-doc """
Runs in the connection process until either side closes; returns the
bytes sent, for the access log.
""".
-spec run({gen_tcp, inet:socket()} | {ssl, ssl:sslsocket()}, module(), term(), options()) -> non_neg_integer().
run(Conn, Module, Arg, #{max_frame := Max, ping_interval := Interval})
->
	_ = setopts(Conn, [{active, once}]),
	_ = erlang:send_after(Interval, self(), {?MODULE, ping}),
	%% Frames the client sent right behind its handshake were read with it.
	Unread = twbs_conn:take_unread(),
	W = #ws{conn = Conn, module = Module, max_frame = Max, ping_interval = Interval, buffer = Unread},
	callback(W, init, [Arg])
.

loop(W = #ws{conn = {_Transport, Sock}})
->
	receive
		{tcp, Sock, Data} -> received(W, Data);
		{ssl, Sock, Data} -> received(W, Data);
		{Closed, Sock} when Closed =:= tcp_closed; Closed =:= ssl_closed -> finish(W, closed);
		{Error, Sock, Reason} when Error =:= tcp_error; Error =:= ssl_error -> finish(W, {error, Reason});
		{?MODULE, ping} -> ping(W);
		%% The server is stopping.
		{twbs, stopping} -> close(W, 1001, <<"server stopping">>, shutdown);
		Message -> callback(W, handle_info, [Message, W#ws.state])
	end
.

received(W = #ws{conn = Conn, buffer = Buffer}, Data)
->
	_ = setopts(Conn, [{active, once}]),
	next(W#ws{buffer = <<Buffer/binary, Data/binary>>, seen = true})
.

%% Handles every whole frame in the buffer before waiting for more.
next(W = #ws{buffer = Buffer, max_frame = Max})
->
	case parse(Buffer, Max) of
		more -> loop(W);
		{error, Code} -> close(W, Code, <<>>, {protocol_error, Code});
		{Frame, Rest} -> frame(Frame, W#ws{buffer = Rest})
	end
.

frame({1, ?CLOSE, Payload}, W)
->
	Code = case Payload of
		<<Received:16, _/binary>> -> echo_code(Received);
		_ -> 1000
	end,
	{_, W1} = send(W, encode(?CLOSE, <<Code:16>>)),
	finish(W1, {remote, Code})
;
frame({1, ?PING, Payload}, W)
->
	case send(W, encode(?PONG, Payload)) of
		{ok, W1} -> next(W1);
		{error, W1} -> finish(W1, closed)
	end
;
frame({1, ?PONG, _Payload}, W) -> next(W);
frame({Fin, Op, Payload}, W = #ws{message = none}) when Op =:= ?TEXT; Op =:= ?BINARY
->
	Type = case Op of
		?TEXT -> text;
		?BINARY -> binary
	end,
	case Fin of
		1 -> deliver(Type, Payload, W);
		0 -> next(W#ws{message = {Type, [Payload], byte_size(Payload) + ?FRAGMENT_COST}})
	end
;
%% Every fragment kept costs memory, an empty one too, so each counts
%% ?FRAGMENT_COST bytes on top of its payload: otherwise a client could send
%% empty fragments for ever without reaching max_frame.
frame({Fin, ?CONTINUATION, Payload}, W = #ws{message = {Type, Parts, Size}, max_frame = Max})
->
	Total = Size + byte_size(Payload) + ?FRAGMENT_COST,
	case {Total > Max, Fin} of
		{true, _} -> close(W, 1009, <<>>, too_big);
		{false, 1} -> deliver(Type, iolist_to_binary(lists:reverse([Payload | Parts])), W#ws{message = none});
		{false, 0} -> next(W#ws{message = {Type, [Payload | Parts], Total}})
	end
;
%% Fragmented control frames, a continuation of nothing, a new message in
%% the middle of another, or an unknown opcode.
frame(_Frame, W) -> close(W, 1002, <<>>, {protocol_error, 1002}).

deliver(text, Payload, W)
->
	case unicode:characters_to_binary(Payload, utf8, utf8) of
		Payload -> callback(W, handle_frame, [{text, Payload}, W#ws.state]);
		_ -> close(W, 1007, <<>>, {protocol_error, 1007})
	end
;
deliver(binary, Payload, W) -> callback(W, handle_frame, [{binary, Payload}, W#ws.state]).

%% A close code from the client is sent back, unless it is one that must
%% never be sent.
echo_code(Code) when Code >= 1000, Code =< 1003; Code >= 1007, Code =< 1014; Code >= 3000, Code =< 4999 -> Code;
echo_code(_Code) -> 1002.

%% Each ping_interval: drop a client that sent nothing since the last
%% ping, otherwise ping it again (browsers answer with a pong).
ping(W = #ws{seen = false}) -> close(W, 1001, <<"no answer">>, timeout);
ping(W = #ws{ping_interval = Interval})
->
	_ = erlang:send_after(Interval, self(), {?MODULE, ping}),
	case send(W#ws{seen = false}, encode(?PING, <<>>)) of
		{ok, W1} -> loop(W1);
		{error, W1} -> finish(W1, closed)
	end
.

%% ---------------------------------------------------------------------
%% The callback module
%% ---------------------------------------------------------------------

callback(W = #ws{module = Module}, Function, Args)
->
	Result = try
		apply(Module, Function, Args)
	catch
		Class:Reason:Stack -> {'$crashed', Class, Reason, Stack}
	end,
	act(Result, Function, W)
.

act({ok, State}, _Function, W) -> next(W#ws{state = State});
act({reply, Frames, State}, _Function, W)
->
	case send(W#ws{state = State}, [encode(Frame) || Frame <- frame_list(Frames)]) of
		{ok, W1} -> next(W1);
		{error, W1} -> finish(W1, closed)
	end
;
act({stop, State}, _Function, W) -> close(W#ws{state = State}, 1000, <<>>, normal);
act({'$crashed', Class, Reason, Stack}, Function, W = #ws{module = Module})
->
	logger:error("twbs: ~p:~p/~B failed: ~p:~p ~p", [Module, Function, arity(Function), Class, Reason, Stack], ?LOG),
	close(W, 1011, <<>>, {Class, Reason})
;
act(Other, Function, W = #ws{module = Module})
->
	logger:error("twbs: ~p:~p/~B returned ~p", [Module, Function, arity(Function), Other], ?LOG),
	close(W, 1011, <<>>, {bad_return, Other})
.

arity(init) -> 1;
arity(_Function) -> 2.

frame_list(Frames) when is_list(Frames) -> Frames;
frame_list(Frame) -> [Frame].

%% Our close frame, then a moment for the client's before the connection
%% closes.
close(W, Code, Reason, Why)
->
	case send(W, encode(?CLOSE, <<Code:16, Reason/binary>>)) of
		{ok, W1} -> finish(closing(W1, erlang:monotonic_time(millisecond) + ?CLOSE_WAIT), Why);
		{error, W1} -> finish(W1, Why)
	end
.

closing(W = #ws{conn = {_Transport, Sock}}, Deadline)
->
	receive
		{tcp, Sock, Data} -> closing_data(W, Data, Deadline);
		{ssl, Sock, Data} -> closing_data(W, Data, Deadline);
		{Closed, Sock} when Closed =:= tcp_closed; Closed =:= ssl_closed -> W;
		{Error, Sock, _Reason} when Error =:= tcp_error; Error =:= ssl_error -> W
	after max(0, Deadline - erlang:monotonic_time(millisecond)) -> W
	end
.

closing_data(W = #ws{conn = Conn, buffer = Buffer, max_frame = Max}, Data, Deadline)
->
	case skip_to_close(<<Buffer/binary, Data/binary>>, Max) of
		closed -> W;
		Rest
		->
			_ = setopts(Conn, [{active, once}]),
			closing(W#ws{buffer = Rest}, Deadline)
	end
.

skip_to_close(Buffer, Max)
->
	case parse(Buffer, Max) of
		more -> Buffer;
		{error, _Code} -> closed;
		{{_Fin, ?CLOSE, _Payload}, _Rest} -> closed;
		{_Frame, Rest} -> skip_to_close(Rest, Max)
	end
.

finish(#ws{module = Module, state = State, sent = Sent}, Why)
->
	case erlang:function_exported(Module, terminate, 2) of
		true -> terminate(Module, Why, State);
		false -> ok
	end,
	Sent
.

terminate(Module, Why, State)
->
	try
		_ = Module:terminate(Why, State),
		ok
	catch
		Class:Reason:Stack
		->
			logger:error("twbs: ~p:terminate/2 failed: ~p:~p ~p", [Module, Class, Reason, Stack], ?LOG)
	end
.

%% ---------------------------------------------------------------------
%% Frames
%% ---------------------------------------------------------------------

%% {{Fin, Opcode, Payload}, Rest}, more, or {error, CloseCode}. Frames from
%% a client must be masked; control frames must be whole and short.
parse(Buffer, Max)
->
	case frame_head(Buffer) of
		more -> more;
		{_Fin, Rsv, _Op, _Masked, _Len, _Rest} when Rsv =/= 0 -> {error, 1002};
		{_Fin, _Rsv, _Op, 0, _Len, _Rest} -> {error, 1002};
		{Fin, _Rsv, Op, 1, Len, _Rest} when Op >= ?CLOSE, Fin =:= 0; Op >= ?CLOSE, Len > 125 -> {error, 1002};
		{_Fin, _Rsv, _Op, 1, Len, _Rest} when Len > Max -> {error, 1009};
		{Fin, _Rsv, Op, 1, Len, Rest}
		->
			case Rest of
				<<Mask:4/binary, Payload:Len/binary, After/binary>> -> {{Fin, Op, unmask(Payload, Mask)}, After};
				_ -> more
			end
	end
.

frame_head(<<Fin:1, Rsv:3, Op:4, Masked:1, 126:7, Len:16, Rest/binary>>) -> {Fin, Rsv, Op, Masked, Len, Rest};
frame_head(<<Fin:1, Rsv:3, Op:4, Masked:1, 127:7, Len:64, Rest/binary>>) -> {Fin, Rsv, Op, Masked, Len, Rest};
frame_head(<<Fin:1, Rsv:3, Op:4, Masked:1, Len:7, Rest/binary>>) when Len < 126 -> {Fin, Rsv, Op, Masked, Len, Rest};
frame_head(_Buffer) -> more.

unmask(<<>>, _Mask) -> <<>>;
unmask(Payload, Mask)
->
	Size = byte_size(Payload),
	crypto:exor(Payload, binary:part(binary:copy(Mask, Size div 4 + 1), 0, Size))
.

encode({text, Data}) -> encode(?TEXT, Data);
encode({binary, Data}) -> encode(?BINARY, Data).

%% A whole, unmasked frame: what a server sends.
encode(Op, Payload) -> [<<1:1, 0:3, Op:4>>, length_field(iolist_size(Payload)), Payload].

length_field(Len) when Len < 126 -> <<Len:8>>;
length_field(Len) when Len < 65536 -> <<126:8, Len:16>>;
length_field(Len) -> <<127:8, Len:64>>.

send(W = #ws{conn = {Transport, Sock}, sent = Sent}, Data)
->
	case Transport:send(Sock, Data) of
		ok -> {ok, W#ws{sent = Sent + iolist_size(Data)}};
		{error, _} -> {error, W}
	end
.

setopts({gen_tcp, Sock}, Opts) -> inet:setopts(Sock, Opts);
setopts({ssl, Sock}, Opts) -> ssl:setopts(Sock, Opts).
