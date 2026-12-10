-module(twbs_http).

-moduledoc """
Responses: error pages, writing a response to the socket (whole,
from a file, or streamed), reason phrases and dates.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([count_stream_bytes/1, error_format/1, error_page/2, event_lines/1, http_date/0,
	http_date/1, parse_http_date/1, send_response/4, sse_send/2, sse_stream/3, write_chunk/3]).

%% Spawned by sse_stream/3.
-export([sse_writer/4]).

-include("../include/twbs.hrl").

-define(SSE_PING, <<": ping\n\n">>).

%% ---------------------------------------------------------------------
%% Responses
%% ---------------------------------------------------------------------

-doc """
Errors twbs answers itself: JSON for clients that send or ask for
JSON, an HTML page for everyone else (browsers, plain curl).
""".
error_page(Status, json)
->
	Body = iolist_to_binary(json:encode(#{status => Status, error => list_to_binary(reason(Status))})),
	{Status, [{"Content-Type", "application/json"}], Body}
;
error_page(Status, html)
->
	Title = [integer_to_list(Status), " ", reason(Status)],
	Body = iolist_to_binary([
		"<!DOCTYPE html>\n<html><head><title>", Title, "</title></head>\n",
		"<body><h1>", Title, "</h1></body></html>\n"]),
	{Status, [{"Content-Type", "text/html; charset=utf-8"}], Body}
.

error_format(Headers)
->
	Wanted = [<<"accept">>, <<"content-type">>],
	Values = [twbs_text:lower(Value) || {Name, Value} <- Headers, lists:member(Name, Wanted)],
	case lists:any(fun mentions_json/1, Values) of
		true -> json;
		false -> html
	end
.

mentions_json(Value) -> binary:match(Value, <<"json">>) =/= nomatch.

-doc """
Returns how many body bytes were sent, for the access log. Body is a
binary, {file, File, Offset, Length} for part of a file, or {stream,
Producer, Framing} for a handler's streamed body.
""".
send_response(Conn, Method, {Status, Headers0, Body0}, KeepAlive)
->
	Connection = case {Body0, KeepAlive} of
		{{websocket, _, _, _}, _} -> "Upgrade";
		{_, true} -> "keep-alive";
		{_, false} -> "close"
	end,
	%% A 205 asks the client to reset its form, and has no content (RFC
	%% 9110, 15.3.6).
	Body = case Status of
		205 -> <<>>;
		_ -> Body0
	end,
	%% 204 and 304 responses never carry a body or a Content-Length.
	NoBody = Status =:= 204 orelse Status =:= 304,
	Length = case {NoBody, Body} of
		{true, _} -> [];
		{false, {stream, _, chunked}} -> [{"Transfer-Encoding", "chunked"}];
		{false, {stream, _, close}} -> [];
		{false, {websocket, _, _, _}} -> [];
		{false, _} -> [{"Content-Length", integer_to_list(body_length(Body))}]
	end,
	%% The framing is twbs's alone (RFC 9112, 6.2): a handler's own
	%% Content-Length, Transfer-Encoding or Connection would contradict it.
	%% A Date or Server of the handler's replaces twbs's. Each name is made
	%% lower-case once, for both checks.
	Keyed = [{twbs_conn:header_key(Name), Header} || Header = {Name, _} <- Headers0],
	Headers = [Header || {Key, Header} <- Keyed, not lists:member(Key, ?FRAMING_HEADERS)],
	Own = [Key || {Key, _} <- Keyed],
	Ours = [{<<"date">>, {"Date", http_date()}}, {<<"server">>, {"Server", "twbs"}}],
	Defaults = [Header || {Key, Header} <- Ours, not lists:member(Key, Own)],
	AllHeaders = Defaults ++ [{"Connection", Connection}] ++ Length ++ Headers,
	StatusLine = ["HTTP/1.1 ", integer_to_list(Status), " ", reason(Status), "\r\n"],
	Head = [StatusLine, [[Name, ": ", Value, "\r\n"] || {Name, Value} <- AllHeaders], "\r\n"],
	case {Method =:= 'HEAD' orelse NoBody, Body} of
		{true, _}
		->
			_ = twbs_conn:sock_send(Conn, Head),
			0;
		{false, {file, _File, _Offset, _Length}}
		->
			_ = twbs_conn:sock_send(Conn, Head),
			send_file(Conn, Body);
		{false, {stream, Producer, Framing}}
		->
			_ = twbs_conn:sock_send(Conn, Head),
			run_stream(Conn, Producer, Framing);
		{false, {websocket, Module, Arg, Opts}}
		->
			_ = twbs_conn:sock_send(Conn, Head),
			twbs_ws:run(Conn, Module, Arg, Opts);
		{false, _}
		->
			_ = twbs_conn:sock_send(Conn, [Head, Body]),
			byte_size(Body)
	end
.

body_length({file, _File, _Offset, Length}) -> Length;
body_length(Body) -> byte_size(Body).

%% The producer runs in the connection process, so it can receive the
%% messages it streams out. If it crashes the head has already gone, so
%% all the client can be told is the connection closing early.
run_stream(Conn, Producer, Framing)
->
	put(?STREAM_BYTES, 0),
	try Producer({twbs_stream, Conn, Framing}) of
		_ -> end_stream(Conn, Framing)
	catch
		Class:Reason:Stack
		->
			logger:error("twbs: streamed response failed: ~p:~p ~p", [Class, Reason, Stack], ?LOG),
			_ = twbs_conn:sock_close(Conn),
			ok
	end,
	erase(?STREAM_BYTES)
.

end_stream(Conn, chunked) -> _ = twbs_conn:sock_send(Conn, "0\r\n\r\n"), ok;
end_stream(_Conn, close) -> ok.

-doc """
One piece of a streamed body: a chunk for HTTP/1.1, the bytes as they
are for HTTP/1.0, whose body ends when the connection closes.
""".
write_chunk(Conn, chunked, Data)
->
	twbs_conn:sock_send(Conn, [integer_to_list(iolist_size(Data), 16), "\r\n", Data, "\r\n"])
;
write_chunk(Conn, close, Data) -> twbs_conn:sock_send(Conn, Data).

%% ---------------------------------------------------------------------
%% Server-Sent Events
%% ---------------------------------------------------------------------

-doc """
A writer process is the stream's only writer: the producer's events go
through it, and when nothing has been sent for Heartbeat ms it sends a
comment line of its own. Proxies cut connections that stay quiet, and a
client that has gone is only noticed when a write fails; then the
producer, in this process, gets {twbs, stopping} and should return.
With one writer, a comment can't land in the middle of an event.
""".
sse_stream(Stream, Producer, false) -> Producer(Stream);
sse_stream({twbs_stream, Conn, Framing}, Producer, Heartbeat)
->
	Writer = spawn_link(?MODULE, sse_writer, [Conn, Framing, self(), Heartbeat]),
	try
		Producer({twbs_sse, Writer})
	after
		stop_writer(Writer)
	end
.

sse_send(Writer, Data) -> writer_call(Writer, {send, Data}).

%% Waits for a comment being written to finish, so the end of the body
%% can't overtake it, and counts the comments for the access log.
stop_writer(Writer)
->
	case writer_call(Writer, stop) of
		{ok, Bytes} -> count_stream_bytes(Bytes);
		{error, closed} -> ok
	end
.

%% Answered once the writer has done it; {error, closed} if it has gone.
writer_call(Writer, Request)
->
	Ref = monitor(process, Writer),
	Writer ! {?MODULE, self(), Ref, Request},
	receive
		{Ref, Reply}
		->
			demonitor(Ref, [flush]),
			Reply;
		{'DOWN', Ref, process, Writer, _Reason} -> {error, closed}
	end
.

sse_writer(Conn, Framing, Owner, Heartbeat) -> writer(Conn, Framing, Owner, Heartbeat, 0, true).

%% Bytes counts the comment lines sent. Open is false once a write has
%% failed: the client has gone, so there are no more comment lines.
writer(Conn, Framing, Owner, Heartbeat, Bytes, Open)
->
	receive
		{?MODULE, From, Ref, {send, Data}}
		->
			Result = write_chunk(Conn, Framing, Data),
			From ! {Ref, Result},
			writer(Conn, Framing, Owner, Heartbeat, Bytes, Open andalso Result =:= ok);
		{?MODULE, From, Ref, stop} -> From ! {Ref, {ok, Bytes}}
	after quiet_time(Heartbeat, Open)
		->
			case write_chunk(Conn, Framing, ?SSE_PING) of
				ok -> writer(Conn, Framing, Owner, Heartbeat, Bytes + byte_size(?SSE_PING), true);
				{error, _}
				->
					Owner ! ?STOPPING,
					writer(Conn, Framing, Owner, Heartbeat, Bytes, false)
			end
	end
.

quiet_time(Heartbeat, true) -> Heartbeat;
quiet_time(_Heartbeat, false) -> infinity.

count_stream_bytes(Size)
->
	case get(?STREAM_BYTES) of
		undefined -> ok;
		Sent -> _ = put(?STREAM_BYTES, Sent + Size), ok
	end
.

-doc """
id, event and retry, then the data one line each; a field's own line
breaks would end it early, so they are dropped from all but data.
""".
event_lines(Event)
->
	Fields = [{Name, maps:get(Key, Event)} || {Key, Name} <- [{id, "id"}, {event, "event"}], maps:is_key(Key, Event)],
	Retry = [["retry: ", integer_to_list(Ms), "\n"] || {ok, Ms} <- [maps:find(retry, Event)], is_integer(Ms)],
	Comment = [[": ", one_line(Text), "\n"] || {ok, Text} <- [maps:find(comment, Event)]],
	Data = case maps:find(data, Event) of
		{ok, Text} -> [["data: ", Line, "\n"] || Line <- data_lines(Text)];
		error -> []
	end,
	[Comment, [[Name, ": ", one_line(Value), "\n"] || {Name, Value} <- Fields], Retry, Data]
.

one_line(Text) -> binary:replace(iolist_to_binary(Text), [<<"\r">>, <<"\n">>], <<>>, [global]).

data_lines(Text) -> binary:split(iolist_to_binary(Text), [<<"\r\n">>, <<"\n">>, <<"\r">>], [global]).

%% The file goes out in chunks of ?FILE_CHUNK bytes, each an ordinary
%% socket write, over HTTP and HTTPS alike. file:sendfile would hand the
%% copying to the kernel over plain TCP, but on Linux send_timeout doesn't
%% apply to it: a client that asks for a big file and never reads would
%% hold its connection forever.
send_file(Conn, {file, File, Offset, Length})
->
	case file:open(File, [read, raw, binary]) of
		{ok, Fd}
		->
			Sent = send_chunks(Conn, Fd, Offset, Length, 0),
			_ = file:close(Fd),
			Sent;
		{error, _} -> 0
	end
.

send_chunks(_Conn, _Fd, _Offset, 0, Sent) -> Sent;
send_chunks(Conn, Fd, Offset, Left, Sent)
->
	case file:pread(Fd, Offset, min(Left, ?FILE_CHUNK)) of
		{ok, Data}
		->
			case twbs_conn:sock_send(Conn, Data) of
				ok -> send_chunks(Conn, Fd, Offset + byte_size(Data), Left - byte_size(Data), Sent + byte_size(Data));
				{error, _} -> Sent
			end;
		_ -> Sent
	end
.

reason(101) -> "Switching Protocols";
reason(200) -> "OK";
reason(201) -> "Created";
reason(202) -> "Accepted";
reason(204) -> "No Content";
reason(205) -> "Reset Content";
reason(206) -> "Partial Content";
reason(301) -> "Moved Permanently";
reason(302) -> "Found";
reason(303) -> "See Other";
reason(304) -> "Not Modified";
reason(307) -> "Temporary Redirect";
reason(308) -> "Permanent Redirect";
reason(400) -> "Bad Request";
reason(401) -> "Unauthorized";
reason(403) -> "Forbidden";
reason(404) -> "Not Found";
reason(405) -> "Method Not Allowed";
reason(406) -> "Not Acceptable";
reason(408) -> "Request Timeout";
reason(409) -> "Conflict";
reason(410) -> "Gone";
reason(412) -> "Precondition Failed";
reason(413) -> "Content Too Large";
reason(414) -> "URI Too Long";
reason(415) -> "Unsupported Media Type";
reason(416) -> "Range Not Satisfiable";
reason(417) -> "Expectation Failed";
reason(422) -> "Unprocessable Content";
reason(429) -> "Too Many Requests";
reason(431) -> "Request Header Fields Too Large";
reason(500) -> "Internal Server Error";
reason(501) -> "Not Implemented";
reason(502) -> "Bad Gateway";
reason(503) -> "Service Unavailable";
reason(504) -> "Gateway Timeout";
reason(505) -> "HTTP Version Not Supported";
%% The reason text is optional in HTTP/1.1; an empty one is valid.
reason(_) -> "".

-doc """
Every response carries the time it was made (RFC 9110, 6.6.1), in the
form "Tue, 01 Dec 2026 19:12:10 GMT".
""".
http_date() -> http_date(erlang:system_time(second)).

http_date(Posix)
->
	{{Year, Month, Day}, {Hour, Minute, Second}} = calendar:system_time_to_universal_time(Posix, second),
	WeekDay = day_name(calendar:day_of_the_week(Year, Month, Day)),
	Time = [digits(Hour, 2), ":", digits(Minute, 2), ":", digits(Second, 2)],
	[WeekDay, ", ", digits(Day, 2), " ", month_name(Month), " ", digits(Year, 4), " ", Time, " GMT"]
.

%% N in decimal, with zeros in front to make Width digits. Every response
%% has a Date, and io_lib:format takes several times as long.
digits(N, Width)
->
	Digits = integer_to_list(N),
	lists:duplicate(max(0, Width - length(Digits)), $0) ++ Digits
.

day_name(N) -> element(N, {"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}).

month_name(N) -> element(N, {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}).

-doc """
An HTTP date -> {ok, Posix}; error for anything else. All three forms
are taken (RFC 9110, 5.6.7):

```text
Sun, 06 Nov 1994 08:49:37 GMT     the one in use
Sunday, 06-Nov-94 08:49:37 GMT    RFC 850
Sun Nov  6 08:49:37 1994          C's asctime
```
""".
parse_http_date(<<_WeekDay:3/binary, ", ", D:2/binary, " ", Mon:3/binary, " ", Y:4/binary, " ", Clock:8/binary,
		" GMT">>)
->
	to_posix(Y, Mon, D, Clock)
;
parse_http_date(<<_WeekDay:3/binary, " ", Mon:3/binary, " ", D:2/binary, " ", Clock:8/binary, " ", Y:4/binary>>)
->
	to_posix(Y, Mon, D, Clock)
;
parse_http_date(Value) when is_binary(Value)
->
	case binary:split(Value, <<", ">>) of
		[_WeekDay, <<D:2/binary, "-", Mon:3/binary, "-", YY:2/binary, " ", Clock:8/binary, " GMT">>]
		->
			to_posix(rfc850_year(YY), Mon, D, Clock);
		_ -> error
	end
;
parse_http_date(_Value) -> error.

to_posix(Y, Mon, D, <<H:2/binary, ":", Mi:2/binary, ":", S:2/binary>>)
->
	try
		Date = {number(Y), month_number(Mon), number(twbs_text:trim(D))},
		Time = {Hour, Minute, Second} = {number(H), number(Mi), number(S)},
		true = calendar:valid_date(Date) andalso Hour < 24 andalso Minute < 60 andalso Second < 61,
		{ok, calendar:datetime_to_gregorian_seconds({Date, Time}) - ?UNIX_EPOCH}
	catch
		_:_ -> error
	end
;
to_posix(_Y, _Mon, _D, _Clock) -> error.

number(Integer) when is_integer(Integer) -> Integer;
number(Digits) -> binary_to_integer(Digits).

%% A two-digit year more than 50 years ahead is the last one before now
%% that ends in those digits (RFC 9110, 5.6.7).
rfc850_year(YY)
->
	{{Now, _, _}, _} = calendar:universal_time(),
	Year = Now - Now rem 100 + binary_to_integer(YY),
	case Year > Now + 50 of
		true -> Year - 100;
		false -> Year
	end
.

month_number(<<"Jan">>) -> 1;
month_number(<<"Feb">>) -> 2;
month_number(<<"Mar">>) -> 3;
month_number(<<"Apr">>) -> 4;
month_number(<<"May">>) -> 5;
month_number(<<"Jun">>) -> 6;
month_number(<<"Jul">>) -> 7;
month_number(<<"Aug">>) -> 8;
month_number(<<"Sep">>) -> 9;
month_number(<<"Oct">>) -> 10;
month_number(<<"Nov">>) -> 11;
month_number(<<"Dec">>) -> 12.
