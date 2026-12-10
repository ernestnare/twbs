-module(twbs_conn).

-moduledoc """
A connection's process: TLS handshake, then requests one after
another (keep-alive), reading each, finding its client behind trusted
proxies, and sending the answer.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([accept/2, connection/2, context/1, deadline/1, draining/0, header/2, header_key/1, linger_close/1,
	peer/1, peer_ip/1, send_continue/3, sock_close/1, sock_recv/3, sock_send/2, sock_setopts/2, take_unread/0,
	time_left/1, trusted/2]).

%% Started or called through ?MODULE, so that running processes move on to
%% newly loaded code.
-export([client_loop/2]).

-include("../include/twbs.hrl").

-doc """
A connection's own process. It waits until the acceptor has handed it
the socket, and takes itself off the list of open connections when done.
""".
connection(Conn = {_Transport, Sock}, Key)
->
	receive
		{go, Sock} -> ok
	end,
	try
		start_conn(Conn, Key)
	after
		catch ets:delete(?CONNS, self())
	end
.

accept(http, LSock)
->
	case gen_tcp:accept(LSock) of
		{ok, Sock} -> {ok, {gen_tcp, Sock}};
		Error -> Error
	end
;
accept(https, LSock)
->
	case ssl:transport_accept(LSock) of
		{ok, Sock} -> {ok, {ssl, Sock}};
		Error -> Error
	end
.

%% The TLS handshake runs here, in the connection's own process, so a
%% slow or broken client can't hold up the acceptor.
start_conn(Conn = {gen_tcp, _Sock}, Key) -> ready(Conn, Key);
start_conn({ssl, Sock}, Key)
->
	case ssl:handshake(Sock, ?HANDSHAKE_TIMEOUT) of
		{ok, TlsSock} -> ready({ssl, TlsSock}, Key);
		{error, _} -> ssl:close(Sock)
	end
.

%% A client that stops reading would otherwise keep a write, and the
%% connection's process and place, forever.
ready(Conn, Key)
->
	case context(Key) of
		#{limits := #{send_timeout := Timeout}}
		->
			_ = sock_setopts(Conn, [{send_timeout, Timeout}, {send_timeout_close, true}]),
			?MODULE:client_loop(Conn, Key);
		undefined -> sock_close(Conn)
	end
.

-doc """
A connection is {gen_tcp, Socket} or {ssl, Socket}. Both modules have
the same recv, send and close; options and the peer address go through
inet for plain TCP. The socket stays in raw mode: bytes read past a
request head (the start of a body, or the next request) wait in the
process dictionary, and the next read takes them first.
""".
sock_recv({Transport, Sock}, Len, Timeout)
->
	case take_unread() of
		<<>> -> Transport:recv(Sock, Len, Timeout);
		Unread when Len =:= 0 -> {ok, Unread};
		<<Data:Len/binary, Rest/binary>>
		->
			keep_unread(Rest),
			{ok, Data};
		Unread
		->
			case Transport:recv(Sock, Len - byte_size(Unread), Timeout) of
				{ok, More} -> {ok, <<Unread/binary, More/binary>>};
				Error -> Error
			end
	end
.

-doc "The bytes read but not used yet; they are the caller's from now on.".
take_unread()
->
	case erase(?UNREAD) of
		undefined -> <<>>;
		Unread -> Unread
	end
.

keep_unread(<<>>) -> ok;
keep_unread(Unread) -> _ = put(?UNREAD, Unread), ok.

sock_send({Transport, Sock}, Data) -> Transport:send(Sock, Data).

sock_close({Transport, Sock}) -> Transport:close(Sock).

sock_shutdown({Transport, Sock}, How) -> Transport:shutdown(Sock, How).

-doc """
Closing while the client is still sending makes the system reset the
connection, and the client may lose the response we just sent. So stop
writing, read and drop whatever is still coming for a moment, then
close (RFC 9112, 9.6).
""".
linger_close(Conn)
->
	_ = sock_shutdown(Conn, write),
	discard_input(Conn, deadline(?LINGER_TIMEOUT)),
	sock_close(Conn)
.

discard_input(Conn, Deadline)
->
	case sock_recv(Conn, 0, time_left(Deadline)) of
		{ok, _Data} -> discard_input(Conn, Deadline);
		_ -> ok
	end
.

sock_setopts({gen_tcp, Sock}, Opts) -> inet:setopts(Sock, Opts);
sock_setopts({ssl, Sock}, Opts) -> ssl:setopts(Sock, Opts).

sock_peer({gen_tcp, Sock}) -> inet:peername(Sock);
sock_peer({ssl, Sock}) -> ssl:peername(Sock).

%% ---------------------------------------------------------------------
%% Connection handler
%% ---------------------------------------------------------------------

-doc """
The listener's context: its options, kept in persistent_term by twbs
(reading it copies nothing) and read again for every request, so
`twbs:reconfigure/1` reaches connections that are already open.
""".
-spec context(term()) -> map() | undefined.
context(Key) -> persistent_term:get(Key, undefined).

client_loop(Conn, Key)
->
	case context(Key) of
		undefined -> sock_close(Conn);
		Ctx -> serve(Conn, Key, Ctx)
	end
.

serve(Conn, Key, Ctx = #{scheme := Scheme, cors := Cors, limits := Limits})
->
	case read_request(Conn, Limits) of
		%% The connection may have waited a while for this request: answer it
		%% with the options as they are now.
		{ok, Req, KeepAlive} -> answer(Conn, Key, Req, KeepAlive, latest(Key, Ctx));
		{error, Status, Headers}
		->
			Started = erlang:monotonic_time(),
			Peer = peer(Conn),
			Bare = #{
				scheme => Scheme,
				method => <<"-">>,
				path => undefined,
				headers => Headers,
				peer => Peer,
				client => peer_ip(Peer)},
			Req = with_request_id(Bare, maps:get(trusted_proxies, Ctx)),
			started(Req),
			Error = twbs_cors:add_cors(twbs_http:error_page(Status, twbs_http:error_format(Headers)), Headers, Cors),
			Present = header_keys(Error),
			Response = request_id_header(secure(Error, Present, Req, Ctx), Present, Req),
			Bytes = twbs_http:send_response(Conn, 'GET', Response, false),
			finished(Req, Response, Bytes, Started),
			linger_close(Conn);
		{error, _} -> sock_close(Conn)
	end
.

answer(Conn, Key, Req0 = #{method := Method, headers := Headers}, KeepAlive0, Ctx)
->
	#{scheme := Scheme, cors := Cors, trusted_proxies := Proxies} = Ctx,
	Started = erlang:monotonic_time(),
	Req = with_request_id(forwarded(Req0#{scheme => Scheme}, Proxies), Proxies),
	started(Req),
	Answer = twbs_cors:add_cors(framing(twbs_router:dispatch(Req, Ctx), Req), Headers, Cors),
	Present = header_keys(Answer),
	Response = request_id_header(secure(Answer, Present, Req, Ctx), Present, Req),
	KeepAlive = KeepAlive0 andalso not draining() andalso not closes(Response, Present),
	Bytes = twbs_http:send_response(Conn, Method, Response, KeepAlive),
	finished(Req, Response, Bytes, Started),
	case {KeepAlive, Req} of
		{true, _}
		->
			twbs:mark(idle),
			?MODULE:client_loop(Conn, Key);
		%% An upload that was refused is still coming in.
		{false, #{upload := _}} -> linger_close(Conn);
		{false, _} -> sock_close(Conn)
	end
.

latest(Key, Ctx)
->
	case context(Key) of
		undefined -> Ctx;
		Latest -> Latest
	end
.

%% The security headers, the Content-Security-Policy, the headers that are an
%% option each, and HSTS over HTTPS when it is on, added to every response
%% unless the handler set the same header itself. A context from before a
%% code upgrade may not have the newer options. Present has the response's
%% header names, lower-case.
secure({Status, Headers, Body}, Present, #{scheme := Scheme}, Ctx = #{security_headers := On, hsts := Hsts})
->
	Csp = case lists:member(<<"content-security-policy">>, Present) of
		true -> [];
		false -> csp_headers(maps:get(csp, Ctx, false), On)
	end,
	Wanted = security_headers(On) ++ Csp ++ option_headers(Ctx) ++ hsts_header(Scheme, Hsts),
	{Status, Headers ++ [Header || Header = {Name, _} <- Wanted, not lists:member(header_key(Name), Present)], Body}
.

security_headers(true) -> ?SECURITY_HEADERS;
security_headers(false) -> [].

csp_headers(false, true) -> [{"Content-Security-Policy", ?NO_FRAMING}];
csp_headers(false, false) -> [];
csp_headers({report_only, Policy}, On)
->
	[{"Content-Security-Policy-Report-Only", Policy} | csp_headers(false, On)]
;
csp_headers(Policy, _On) -> [{"Content-Security-Policy", Policy}].

option_headers(Ctx)
->
	[{Name, Value} || {Key, Name} <- ?OPTION_HEADERS, Value <- [maps:get(Key, Ctx, false)], Value =/= false]
.

hsts_header(https, Age) when is_integer(Age) -> [{"Strict-Transport-Security", "max-age=" ++ integer_to_list(Age)}];
hsts_header(_Scheme, _Hsts) -> [].

header_key(Name) -> twbs_text:lower(Name).

%% A response's header names, lower-case, worked out once for the checks
%% that follow.
header_keys({_Status, Headers, _Body}) -> [header_key(Name) || {Name, _} <- Headers].

%% A streamed body goes chunked to HTTP/1.1 clients; HTTP/1.0 has no
%% chunks, so there it ends when the connection closes.
framing({Status, Headers, {stream, Producer}}, #{version := {1, Minor}}) when Minor >= 1
->
	{Status, Headers, {stream, Producer, chunked}}
;
framing({Status, Headers, {stream, Producer}}, _Req) -> {Status, Headers, {stream, Producer, close}};
%% Handlers see HEAD as GET, but a HEAD can't become a WebSocket.
framing({101, _Headers, {websocket, _Module, _Arg, _Opts}}, #{method := 'HEAD'})
->
	{400, [{"Content-Type", "text/plain"}], <<"Not a WebSocket handshake\n">>}
;
framing(Response, _Req) -> Response.

closes({_Status, _Headers, {stream, _Producer, close}}, _Present) -> true;
closes({_Status, _Headers, {websocket, _Module, _Arg, _Opts}}, _Present) -> true;
%% The Connection header is twbs's to send, but a handler's Connection:
%% close still ends the connection after its answer.
closes({_Status, Headers, _Body}, Present)
->
	case lists:member(<<"connection">>, Present) of
		true
		->
			Values = [Value || {Name, Value} <- Headers, header_key(Name) =:= <<"connection">>],
			lists:member(<<"close">>, connection_tokens(Values));
		false -> false
	end
.

-doc """
Has the server, while stopping, told this connection to finish? The
answer is kept, so a producer that asked first doesn't hide it from
the connection.
""".
draining()
->
	receive
		?STOPPING
		->
			_ = put(?STOPPING_FLAG, true),
			true
	after 0 -> get(?STOPPING_FLAG) =:= true
	end
.

%% The request's start and stop events (twbs_events), and its line in the
%% access log.
started(Req)
->
	Measurements = #{system_time => erlang:system_time(), monotonic_time => erlang:monotonic_time()},
	twbs_events:execute([twbs, request, start], Measurements, request_meta(Req))
.

finished(Req, Response = {Status, _, _}, Bytes, Started)
->
	Duration = erlang:monotonic_time() - Started,
	log_access(Req, Response, Bytes, Duration),
	Meta = (request_meta(Req))#{status => Status},
	twbs_events:execute([twbs, request, stop], #{duration => Duration, response_bytes => Bytes}, Meta)
.

request_meta(Req) -> maps:with([method, path, scheme, client, request_id], Req).

%% One report per request, which twbs_log writes as a line of text or JSON.
log_access(Req = #{scheme := Scheme, method := Method, path := Path}, {Status, _, _}, Bytes, Duration)
->
	Agent = case header(<<"user-agent">>, maps:get(headers, Req, [])) of
		undefined -> <<"-">>;
		Value -> Value
	end,
	Report = #{
		type => access,
		client => list_to_binary(client(maps:get(client, Req, undefined))),
		scheme => Scheme,
		method => Method,
		path => printable(Path),
		status => Status,
		bytes => Bytes,
		ms => erlang:convert_time_unit(Duration, native, millisecond),
		agent => Agent,
		request_id => maps:get(request_id, Req, <<"-">>)},
	logger:notice(Report, ?ACCESS)
.

%% The request's id: a trusted proxy's X-Request-Id when it is a sane one,
%% else a new random one. The answer carries it back.
with_request_id(Req = #{headers := Headers, peer := Peer}, Proxies)
->
	Id = case {from_proxy(Peer, Proxies), header(<<"x-request-id">>, Headers)} of
		{true, Given} when is_binary(Given), byte_size(Given) >= 1, byte_size(Given) =< 128 -> sane_id(Given);
		_ -> undefined
	end,
	Req#{request_id => new_id(Id)}
.

%% Only a trusted proxy's X-Request-Id is kept: one a client made up could
%% tie its requests to someone else's in the logs.
from_proxy(Peer, Proxies)
->
	case peer_ip(Peer) of
		undefined -> false;
		Ip -> trusted(Ip, Proxies)
	end
.

sane_id(Id)
->
	case lists:all(fun id_char/1, binary_to_list(Id)) of
		true -> Id;
		false -> undefined
	end
.

id_char(Char) when Char >= $a, Char =< $z; Char >= $A, Char =< $Z; Char >= $0, Char =< $9 -> true;
id_char(Char) -> lists:member(Char, "._:-").

new_id(undefined) -> binary:encode_hex(crypto:strong_rand_bytes(8), lowercase);
new_id(Id) -> Id.

%% Unless the handler set one itself.
request_id_header(Response = {Status, Headers, Body}, Present, #{request_id := Id})
->
	case lists:member(<<"x-request-id">>, Present) of
		true -> Response;
		false -> {Status, [{"X-Request-Id", Id} | Headers], Body}
	end
.


client(undefined) -> "-";
client(Ip) -> inet:ntoa(Ip).

%% ---------------------------------------------------------------------
%% Reverse proxies. Behind a trusted proxy the client is the right-most
%% X-Forwarded-For address that isn't a trusted proxy itself: a client can
%% put anything into the header, but only to the left of what its proxy
%% adds. The scheme comes from X-Forwarded-Proto, read the same way. Without
%% a trusted proxy in front, both headers are ignored and the client is the
%% peer.
%% ---------------------------------------------------------------------

forwarded(Req = #{peer := Peer, headers := Headers, scheme := Scheme}, Proxies)
->
	PeerIp = peer_ip(Peer),
	case PeerIp =/= undefined andalso trusted(PeerIp, Proxies) of
		false -> Req#{client => PeerIp};
		true
		->
			Chain = [PeerIp | lists:reverse(forwarded_for(header(<<"x-forwarded-for">>, Headers)))],
			{Client, Hops} = first_untrusted(Chain, Proxies, 0),
			Proto = forwarded_proto(header(<<"x-forwarded-proto">>, Headers), Hops, Scheme),
			Req#{client => Client, scheme => Proto}
	end
.

peer_ip({Ip, _Port}) -> Ip;
peer_ip(_Peer) -> undefined.

%% The client, and how many trusted proxies are in front of it. All of the
%% chain trusted: the left-most address is the best there is.
first_untrusted([Ip], _Proxies, Hops) -> {Ip, Hops};
first_untrusted([Ip | Rest], Proxies, Hops)
->
	case trusted(Ip, Proxies) of
		true -> first_untrusted(Rest, Proxies, Hops + 1);
		false -> {Ip, Hops}
	end
.

forwarded_for(undefined) -> [];
forwarded_for(Value)
->
	[Ip || Part <- binary:split(Value, <<",">>, [global]), {ok, Ip} <- [forwarded_address(twbs_text:trim(Part))]]
.

%% "203.0.113.7", "203.0.113.7:4711", "2001:db8::1" or "[2001:db8::1]:4711".
forwarded_address(<<"[", Rest/binary>>)
->
	[Address | _] = binary:split(Rest, <<"]">>),
	inet:parse_strict_address(binary_to_list(Address))
;
forwarded_address(Text)
->
	case binary:split(Text, <<":">>, [global]) of
		[Host, _Port] -> inet:parse_strict_address(binary_to_list(Host));
		_ -> inet:parse_strict_address(binary_to_list(Text))
	end
.

%% A proxy that adds to X-Forwarded-Proto rather than replacing it leaves
%% whatever the client sent on the left, so the left-most value can be
%% made up ("https, http"). The scheme is the value the trusted proxy that
%% the client reached added: counted from the right, one per trusted proxy
%% (Hops of them), and never further left than that. A proxy that replaces
%% the header leaves one value, its own.
forwarded_proto(undefined, _Hops, Scheme) -> Scheme;
forwarded_proto(Value, Hops, Scheme)
->
	FromRight = lists:reverse(binary:split(Value, <<",">>, [global])),
	Index = max(0, min(Hops - 1, length(FromRight) - 1)),
	case twbs_text:lower(twbs_text:trim(lists:nth(Index + 1, FromRight))) of
		<<"https">> -> https;
		<<"http">> -> http;
		_ -> Scheme
	end
.

trusted(Ip, Proxies) -> [Net || {Net, Prefix} <- Proxies, in_network(Ip, Net, Prefix)] =/= [].

in_network(Ip, Net, Prefix) when tuple_size(Ip) =:= tuple_size(Net)
->
	Shift = twbs:address_bits(Ip) - Prefix,
	ip_number(Ip) bsr Shift =:= ip_number(Net) bsr Shift
;
in_network(_Ip, _Net, _Prefix) -> false.

ip_number(Ip)
->
	Width = case tuple_size(Ip) of
		4 -> 8;
		8 -> 16
	end,
	Bits = Width * tuple_size(Ip),
	<<Number:Bits>> = << <<Part:Width>> || Part <- tuple_to_list(Ip) >>,
	Number
.

%% Returns {ok, Req, KeepAlive}; {error, HttpStatus, Headers} for requests
%% we answer with an error page (Headers decide between HTML and JSON); or
%% {error, Reason} when the connection is gone or sat idle too long.
read_request(Conn, Limits = #{idle_timeout := Idle}) -> read_request(Conn, Limits, deadline(Idle), 1).

%% One empty line before the request line is skipped (RFC 9112, 2.2): some
%% clients send a line end after a POST body.
read_request(Conn, Limits = #{max_header_size := Max}, Deadline, Blanks)
->
	case read_packet(Conn, http_bin, Max, Deadline) of
		{ok, {http_request, Method, Uri, Version}}
		->
			twbs:mark(busy),
			read_after_request_line(Conn, {Method, Uri, Version}, Limits);
		{ok, {http_error, Line}} when Blanks > 0, Line =:= <<"\r\n">> orelse Line =:= <<"\n">>
		->
			read_request(Conn, Limits, Deadline, Blanks - 1);
		{ok, {http_error, _}} -> {error, 400, []};
		{error, emsgsize} -> {error, 414, []};
		{error, Reason} -> {error, Reason}
	end
.

%% A version other than HTTP/1.x gets 505, and a request line over
%% max_header_size 414; then the headers, which share that limit with it.
read_after_request_line(Conn, {Method, Uri, Version0}, Limits)
->
	#{max_header_size := Max, header_timeout := Timeout} = Limits,
	case {http_version(Version0), request_line_size(Method, Uri)} of
		{error, _} -> {error, 505, []};
		{_, Size} when Size > Max -> {error, 414, []};
		{Version, Size}
		->
			case read_headers(Conn, [], 0, Size, deadline(Timeout), Limits) of
				{ok, Headers} -> read_rest(Conn, {Method, Uri, Version}, Headers, Limits);
				{error, Status} when is_integer(Status) -> {error, Status, []};
				HeaderError -> HeaderError
			end
	end
.

%% A later HTTP/1.x is answered as HTTP/1.1, the highest this server knows
%% (RFC 9110, 2.5). HTTP/0.9 and HTTP/2 and up aren't spoken here.
http_version({1, 0}) -> {1, 0};
http_version({1, Minor}) when Minor >= 1 -> {1, 1};
http_version(_Version) -> error.

%% A rough count of the request line's bytes, for max_header_size.
request_line_size(Method, Uri) -> byte_size(term_text(Method)) + uri_size(Uri) + 12.

term_text(Atom) when is_atom(Atom) -> atom_to_binary(Atom);
term_text(Bin) -> Bin.

uri_size({abs_path, Path}) -> byte_size(Path);
uri_size({absoluteURI, _Scheme, Host, _Port, Path}) -> byte_size(Host) + byte_size(Path) + 16;
uri_size({scheme, Scheme, Rest}) -> byte_size(Scheme) + byte_size(Rest);
uri_size(_Uri) -> 1.

%% After the headers: check Host and Expect, then read the body.
read_rest(Conn, {Method, Uri, Version}, Headers, Limits = #{body_timeout := BodyTimeout})
->
	case check_headers(Version, Headers) of
		ok
		->
			case read_body(Conn, Version, Headers, deadline(BodyTimeout), Limits) of
				{ok, Body}
				->
					Req = request(Conn, Method, Uri, Headers, Body),
					{ok, Req#{version => Version}, keep_alive(Version, Headers)};
				%% Read later, and only if the request gets as far as a handler;
				%% the connection closes after it either way.
				{upload, Len}
				->
					Req = request(Conn, Method, Uri, Headers, <<>>),
					{ok, Req#{version => Version, upload => {Conn, Len}}, false};
				{error, Status} when is_integer(Status) -> {error, Status, Headers};
				BodyError -> BodyError
			end;
		{error, Status} -> {error, Status, Headers}
	end
.

request(Conn, Method, Uri, Headers, Body)
->
	{Path, Query} = split_uri(request_path(Uri)),
	#{
		method => method(Method),
		path => Path,
		query => parse_query(Query),
		query_string => Query,
		headers => target_host(Uri, Headers),
		body => Body,
		peer => peer(Conn)}
.

%% A request sent in absolute-form (GET http://host/path) names its host
%% in the request line, and that wins over the Host header (RFC 9112,
%% 3.2.2), so virtual hosts and redirects see the same host.
target_host({absoluteURI, _Scheme, Host, Port, _Path}, Headers)
->
	Authority = case Port of
		undefined -> Host;
		_ -> <<Host/binary, ":", (integer_to_binary(Port))/binary>>
	end,
	[{<<"host">>, Authority} | lists:keydelete(<<"host">>, 1, Headers)]
;
target_host(_Uri, Headers) -> Headers.

%% An HTTP/1.1 request needs exactly one Host header, no request may have
%% two, and one that isn't a host gets 400 too (RFC 9112, 3.2). An Expect
%% other than 100-continue can't be met (RFC 9110, 10.1.1).
%% Content-Length and Transfer-Encoding may each come only once: a proxy
%% in front that reads the other copy than twbs does would see a different
%% request boundary, which is how request smuggling works (RFC 9112, 6.3).
%% HTTP/1.0 has no Transfer-Encoding, so one there may have come past a
%% proxy that didn't read it: its framing can't be trusted (RFC 9112, 6.1).
check_headers(Version, Headers)
->
	Hosts = [Host || {<<"host">>, Host} <- Headers],
	Framing = max(count(<<"content-length">>, Headers), count(<<"transfer-encoding">>, Headers)),
	Bad = [
		Version =:= {1, 1} andalso length(Hosts) =/= 1,
		length(Hosts) > 1,
		not lists:all(fun valid_host/1, Hosts),
		Framing > 1,
		Version =:= {1, 0} andalso header(<<"transfer-encoding">>, Headers) =/= undefined],
	case {lists:member(true, Bad), expect_ok(header(<<"expect">>, Headers))} of
		{true, _} -> {error, 400};
		{false, false} -> {error, 417};
		{false, true} -> ok
	end
.

%% uri-host [":" port] (RFC 9110, 7.2): a name or IPv4 address, or an IPv6
%% address in brackets, then maybe a port. Empty is allowed, for a target
%% without a host.
valid_host(<<"[", Rest/binary>>)
->
	case binary:split(Rest, <<"]">>) of
		[Address, Port] -> Address =/= <<>> andalso only(fun ipv6_char/1, Address) andalso valid_port(Port);
		[_] -> false
	end
;
valid_host(Host)
->
	case binary:split(Host, <<":">>) of
		[Name] -> only(fun name_char/1, Name);
		[Name, Port] -> only(fun name_char/1, Name) andalso only(fun digit/1, Port)
	end
.

valid_port(<<>>) -> true;
valid_port(<<":", Digits/binary>>) -> only(fun digit/1, Digits);
valid_port(_After) -> false.

%% Unreserved, sub-delims and % (RFC 3986, 3.2.2).
name_char(Char) when Char >= $a, Char =< $z; Char >= $A, Char =< $Z; Char >= $0, Char =< $9 -> true;
name_char(Char) -> lists:member(Char, "._~!$&'()*+,;=%-").

ipv6_char(Char) -> hex_digit(Char) orelse Char =:= $: orelse Char =:= $..

%% Whether every byte passes Test.
only(Test, <<Char, Rest/binary>>) -> Test(Char) andalso only(Test, Rest);
only(_Test, <<>>) -> true.

count(Name, Headers) -> length([Value || {Key, Value} <- Headers, Key =:= Name]).

expect_ok(undefined) -> true;
expect_ok(Expect) -> twbs_text:lower(twbs_text:trim(Expect)) =:= <<"100-continue">>.

-doc """
Deadlines are absolute, so a client can't stretch a request by sending
it a byte at a time: every read gets only the time that is left.
""".
deadline(Ms) -> erlang:monotonic_time(millisecond) + Ms.

time_left(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

%% The parser only makes atoms of OPTIONS, GET, HEAD, POST, PUT, DELETE and
%% TRACE; anything else arrives as a binary. Turn PATCH into an atom too so
%% handlers can match all the REST methods the same way. Other methods stay
%% binaries: making atoms from client input would fill the atom table.
method(<<"PATCH">>) -> 'PATCH';
method(Method) -> Method.

%% The next line of a request head (Type http_bin or httph_bin) or of a
%% chunked body (line), parsed by the VM's HTTP parser from the bytes read
%% so far. The socket is read again only while those hold no whole line,
%% so a head that arrives at once takes one read. A line still without its
%% end after Max bytes gets emsgsize, which becomes 414 or 431.
read_packet(Conn = {Transport, Sock}, Type, Max, Deadline)
->
	Unread = take_unread(),
	case erlang:decode_packet(Type, Unread, []) of
		{ok, Packet, Rest}
		->
			keep_unread(Rest),
			{ok, Packet};
		{more, _} when byte_size(Unread) > Max -> {error, emsgsize};
		{more, _}
		->
			case Transport:recv(Sock, 0, time_left(Deadline)) of
				{ok, Data}
				->
					keep_unread(<<Unread/binary, Data/binary>>),
					read_packet(Conn, Type, Max, Deadline);
				Error -> Error
			end;
		{error, Reason} -> {error, Reason}
	end
.

%% Too many headers, or more bytes than max_header_size in all, get 431.
read_headers(_Conn, _Acc, Count, _Bytes, _Deadline, #{max_headers := Max}) when Count >= Max -> {error, 431};
read_headers(_Conn, _Acc, _Count, Bytes, _Deadline, #{max_header_size := Max}) when Bytes > Max -> {error, 431};
read_headers(Conn, Acc, Count, Bytes, Deadline, Limits)
->
	case read_packet(Conn, httph_bin, maps:get(max_header_size, Limits), Deadline) of
		{ok, {http_header, _, Name0, _, Value0}}
		->
			Name = header_name(Name0),
			Size = byte_size(Name) + byte_size(Value0) + 4,
			case field_value(Value0) of
				{ok, Value} -> read_headers(Conn, [{Name, Value} | Acc], Count + 1, Bytes + Size, Deadline, Limits);
				error -> {error, 400}
			end;
		{ok, http_eoh} -> {ok, Acc};
		{ok, {http_error, _}} -> {error, 400};
		{error, timeout} -> {error, 408};
		{error, emsgsize} -> {error, 431};
		{error, Reason} -> {error, Reason}
	end
.

%% CR, LF and NUL have no place in a value, and parsers disagree on what
%% they mean: a lone CR, a NUL, or a value folded onto the next line (which
%% the VM's parser hands over with its line break) gets 400 (RFC 9110,
%% 5.5; RFC 9112, 5.2). Blanks around the value aren't part of it (RFC
%% 9112, 5.1).
field_value(Value)
->
	case binary:match(Value, [<<"\r">>, <<"\n">>, <<0>>]) of
		nomatch -> {ok, twbs_text:trim(Value)};
		_ -> error
	end
.

%% Known headers arrive as atoms ('Content-Length'), others as binaries.
%% Make them all lower-case binaries so handlers have one form to match.
header_name(Name) when is_atom(Name) -> twbs_text:lower(atom_to_binary(Name));
header_name(Name) -> twbs_text:lower(Name).

header(Name, Headers)
->
	case lists:keyfind(Name, 1, Headers) of
		{_, Value} -> Value;
		false -> undefined
	end
.

%% A Content-Length body is read whole. A chunked one's size and trailer
%% lines are parsed as the head's are, each up to max_header_size.
read_body(Conn, Version, Headers, Deadline, #{max_body := MaxBody, max_upload := MaxUpload, max_header_size := MaxLine})
->
	case {header(<<"transfer-encoding">>, Headers), header(<<"content-length">>, Headers)} of
		{undefined, undefined} -> {ok, <<>>};
		{undefined, LenBin}
		->
			case content_length(LenBin) of
				{ok, 0} -> {ok, <<>>};
				{ok, Len} when Len =< MaxBody -> recv_body(Conn, Version, Headers, {length, Len}, Deadline);
				{ok, Len} when Len =< MaxUpload -> {upload, Len};
				{ok, _} -> {error, 413};
				error -> {error, 400}
			end;
		{Encoding, undefined}
		->
			case twbs_text:lower(twbs_text:trim(Encoding)) of
				<<"chunked">> -> recv_body(Conn, Version, Headers, {chunked, MaxBody, MaxLine}, Deadline);
				_ -> {error, 501}
			end;
		_
		->
			%% Both at once is how request smuggling starts: refuse it.
			{error, 400}
	end
.

%% Digits only (RFC 9112, 6.3): binary_to_integer/1 would also take "+7",
%% which a proxy in front may read differently, or refuse, and then the
%% two would disagree on where the request ends.
content_length(Bin)
->
	Digits = twbs_text:trim(Bin),
	case Digits =/= <<>> andalso lists:all(fun digit/1, binary_to_list(Digits)) of
		true -> {ok, binary_to_integer(Digits)};
		false -> error
	end
.

digit(Char) -> Char >= $0 andalso Char =< $9.

hex_digit(Char) -> digit(Char) orelse (Char >= $a andalso Char =< $f) orelse (Char >= $A andalso Char =< $F).

%% How is {length, Len} for a Content-Length body or {chunked, MaxBody,
%% MaxLine}.
recv_body(Conn, Version, Headers, How, Deadline)
->
	send_continue(Conn, Version, Headers),
	Result = read_body_as(How, Conn, Deadline),
	case Result of
		{error, timeout} -> {error, 408};
		_ -> Result
	end
.

read_body_as({length, Len}, Conn, Deadline) -> read_exact(Conn, Len, Deadline);
read_body_as({chunked, MaxBody, MaxLine}, Conn, Deadline) -> read_chunks(Conn, [], 0, Deadline, MaxBody, MaxLine).

-doc """
Clients such as curl wait for this before sending a larger body. HTTP/1.0
has no 100 Continue, so there the expectation is ignored (RFC 9110,
10.1.1).
""".
send_continue(Conn, {1, 1}, Headers)
->
	case header(<<"expect">>, Headers) of
		undefined -> ok;
		Expect
		->
			case twbs_text:lower(Expect) of
				<<"100-continue">> -> sock_send(Conn, <<"HTTP/1.1 100 Continue\r\n\r\n">>);
				_ -> ok
			end
	end
;
send_continue(_Conn, _Version, _Headers) -> ok.

read_exact(Conn, Len, Deadline) -> sock_recv(Conn, Len, time_left(Deadline)).

read_line(Conn, MaxLine, Deadline) -> read_packet(Conn, line, MaxLine, Deadline).

%% A chunked body is "<hex size>[;extension]\r\n<data>\r\n" repeated,
%% ending with a chunk of size 0 and optional trailer lines.
read_chunks(Conn, Acc, Total, Deadline, MaxBody, MaxLine)
->
	case read_line(Conn, MaxLine, Deadline) of
		{ok, Line}
		->
			case chunk_size(Line) of
				{ok, 0} -> skip_trailers(Conn, iolist_to_binary(Acc), 0, MaxLine, Deadline);
				{ok, Len} when Total + Len =< MaxBody
				->
					case read_exact(Conn, Len + 2, Deadline) of
						{ok, <<Data:Len/binary, "\r\n">>}
						->
							read_chunks(Conn, [Acc, Data], Total + Len, Deadline, MaxBody, MaxLine);
						{ok, _} -> {error, 400};
						DataError -> DataError
					end;
				{ok, _} -> {error, 413};
				error -> {error, 400}
			end;
		LineError -> LineError
	end
.

%% Hex digits only, right at the start of the line; spaces may come before
%% an extension (RFC 9112, 7.1.1).
chunk_size(Line)
->
	[Size | _] = binary:split(Line, [<<";">>, <<"\r">>, <<"\n">>]),
	Hex = trailing_blanks_off(Size),
	case Hex =/= <<>> andalso lists:all(fun hex_digit/1, binary_to_list(Hex)) of
		true -> {ok, binary_to_integer(Hex, 16)};
		false -> error
	end
.

trailing_blanks_off(<<>>) -> <<>>;
trailing_blanks_off(Bin)
->
	case binary:last(Bin) of
		Blank when Blank =:= $\s; Blank =:= $\t -> trailing_blanks_off(binary:part(Bin, 0, byte_size(Bin) - 1));
		_ -> Bin
	end
.

skip_trailers(_Conn, _Body, Count, _MaxLine, _Deadline) when Count >= 100 -> {error, 400};
skip_trailers(Conn, Body, Count, MaxLine, Deadline)
->
	case read_line(Conn, MaxLine, Deadline) of
		{ok, <<"\r\n">>} -> {ok, Body};
		{ok, <<"\n">>} -> {ok, Body};
		{ok, _Trailer} -> skip_trailers(Conn, Body, Count + 1, MaxLine, Deadline);
		Error -> Error
	end
.

request_path({abs_path, Path}) -> Path;
request_path({absoluteURI, _, _, _, Path}) -> Path;
%% OPTIONS * asks about the server rather than one resource.
request_path('*') -> <<"*">>;
request_path(_) -> undefined.

%% <<"/a/b?x=1#top">> -> {<<"/a/b">>, <<"x=1">>}
split_uri(undefined) -> {undefined, <<>>};
split_uri(Uri)
->
	[NoFragment | _] = binary:split(Uri, <<"#">>),
	case binary:split(NoFragment, <<"?">>) of
		[Path, Query] -> {Path, Query};
		[Path] -> {Path, <<>>}
	end
.

parse_query(<<>>) -> [];
parse_query(Query)
->
	case uri_string:dissect_query(Query) of
		Pairs when is_list(Pairs) -> Pairs;
		_ -> []
	end
.

peer(Conn)
->
	case sock_peer(Conn) of
		{ok, Peer} -> Peer;
		_ -> undefined
	end
.

printable(undefined) -> <<"-">>;
printable(Path) -> Path.

%% Connection is a list of tokens, maybe spread over several headers.
keep_alive(Version, Headers)
->
	Tokens = connection_tokens([Value || {<<"connection">>, Value} <- Headers]),
	Close = lists:member(<<"close">>, Tokens),
	case Version of
		{1, 1} -> not Close;
		_ -> lists:member(<<"keep-alive">>, Tokens) andalso not Close
	end
.

%% "keep-alive, Upgrade" -> [<<"keep-alive">>, <<"upgrade">>]
connection_tokens(Values)
->
	Split = [Token || Value <- Values, Token <- binary:split(iolist_to_binary(Value), <<",">>, [global])],
	[twbs_text:lower(twbs_text:trim(Token)) || Token <- Split]
.
