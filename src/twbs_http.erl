-module(twbs_http).

%% Responses: error pages, writing a response to the socket (whole,
%% from a file, or streamed), reason phrases and dates.
%% Part of twbs, not for use on its own; see twbs.erl.

%% For twbs's other modules.
-export([count_stream_bytes/1, error_format/1, error_page/2, event_lines/1, http_date/0,
	http_date/1, parse_http_date/1, send_response/4]).

-include("../include/twbs.hrl").

%% ---------------------------------------------------------------------
%% Responses
%% ---------------------------------------------------------------------

%% Errors twbs answers itself: JSON for clients that send or ask for
%% JSON, an HTML page for everyone else (browsers, plain curl).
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

%% Returns how many body bytes were sent, for the access log. Body is a
%% binary, {file, File, Offset, Length} for part of a file, or {stream,
%% Producer, Framing} for a handler's streamed body.
send_response(Conn, Method, {Status, Headers, Body}, KeepAlive)
->
	Connection = case {Body, KeepAlive} of
		{{websocket, _, _, _}, _} -> "Upgrade";
		{_, true} -> "keep-alive";
		{_, false} -> "close"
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
	AllHeaders = [{"Date", http_date()}, {"Server", "twbs"}, {"Connection", Connection}] ++ Length ++ Headers,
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

count_stream_bytes(Size)
->
	case get(?STREAM_BYTES) of
		undefined -> ok;
		Sent -> _ = put(?STREAM_BYTES, Sent + Size), ok
	end
.

%% id, event and retry, then the data one line each; a field's own line
%% breaks would end it early, so they are dropped from all but data.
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

%% sendfile hands the copying to the operating system over plain TCP; TLS
%% has to encrypt every byte, so there the file is read in chunks. The
%% file is opened raw first: sendfile given a file name fails with badarg
%% on Windows.
send_file(Conn, {file, File, Offset, Length})
->
	case file:open(File, [read, raw, binary]) of
		{ok, Fd}
		->
			Sent = send_open_file(Conn, Fd, Offset, Length),
			_ = file:close(Fd),
			Sent;
		{error, _} -> 0
	end
.

send_open_file({gen_tcp, Sock}, Fd, Offset, Length)
->
	case file:sendfile(Fd, Sock, Offset, Length, []) of
		{ok, Sent} -> Sent;
		{error, _} -> 0
	end
;
send_open_file(Conn = {ssl, _Sock}, Fd, Offset, Length) -> send_chunks(Conn, Fd, Offset, Length, 0).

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
%% The reason text is optional in HTTP/1.1; an empty one is valid.
reason(_) -> "".

%% Every response carries the time it was made (RFC 9110, 6.6.1), in the
%% form "Tue, 01 Dec 2026 19:12:10 GMT".
http_date() -> http_date(erlang:system_time(second)).

http_date(Posix)
->
	{{Year, Month, Day}, {Hour, Minute, Second}} = calendar:system_time_to_universal_time(Posix, second),
	WeekDay = day_name(calendar:day_of_the_week(Year, Month, Day)),
	Format = "~s, ~2..0B ~s ~4..0B ~2..0B:~2..0B:~2..0B GMT",
	io_lib:format(Format, [WeekDay, Day, month_name(Month), Year, Hour, Minute, Second])
.

day_name(N) -> element(N, {"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}).

month_name(N) -> element(N, {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}).

%% "Tue, 01 Dec 2026 19:12:10 GMT" -> {ok, Posix}; error for anything else.
parse_http_date(<<_WeekDay:3/binary, ", ", Day:11/binary, " ", Clock:8/binary, " GMT">>)
->
	try
		<<D:2/binary, " ", Mon:3/binary, " ", Y:4/binary>> = Day,
		<<H:2/binary, ":", Mi:2/binary, ":", S:2/binary>> = Clock,
		Date = {binary_to_integer(Y), month_number(Mon), binary_to_integer(D)},
		Time = {binary_to_integer(H), binary_to_integer(Mi), binary_to_integer(S)},
		{ok, calendar:datetime_to_gregorian_seconds({Date, Time}) - ?UNIX_EPOCH}
	catch
		_:_ -> error
	end
;
parse_http_date(_Value) -> error.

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
