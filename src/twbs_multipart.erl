-module(twbs_multipart).

-moduledoc """
multipart/form-data (RFC 7578): what an HTML form with a file input
sends.

```erlang
{ok, Parts} = twbs_multipart:parse(Req)
```

Each part is a map:

```text
#{name := <<"avatar">>,
  filename => <<"me.png">>,                 only for file inputs
  content_type := <<"image/png">>,          text/plain when not given
  headers := [{<<"content-disposition">>, ...}],
  body := Binary | {file, Path, Size}}
```

A body up to max_body arrives in memory and its parts are binaries. A
bigger one (up to max_upload) arrives as the request's body_file; then
every part with a filename is written to a file of its own next to it,
{file, Path, Size}. twbs deletes those files once the handler has
answered, so move (`file:rename/2`) or read the ones to keep in `handle/1`.

Names, filenames and headers are the bytes the client sent: usually
UTF-8, but nothing makes them so. Check before putting them into JSON
or a file name.
""".

-export([parse/1, parse/2]).

-export_type([part/0]).

-type part() :: #{
	name := binary(),
	filename => binary(),
	content_type := binary(),
	headers := [{binary(), binary()}],
	body := binary() | {file, file:filename_all(), non_neg_integer()}}.

-define(CHUNK, 65536).               % read from a body file at a time
-define(MAX_PARTS, 1000).
-define(MAX_PART_HEADERS, 16384).    % bytes of one part's headers
-define(MAX_FIELD, 1048576).         % a part without a filename, read from a file

-type memory_sink() :: {memory, [binary()], non_neg_integer()}.
-type file_sink() :: {file, file:fd(), file:filename_all(), non_neg_integer()}.

-record(mp, {
	delimiter :: binary(),
	phase = preamble :: preamble | delimiter | headers | body | epilogue,
	buffer = <<"\r\n">> :: binary(),
	%% memory, or the body file whose name the part files take after.
	store :: memory | file:filename_all(),
	part = #{} :: map(),
	sink = none :: none | memory_sink() | file_sink(),
	parts = [] :: [part()],
	count = 0 :: non_neg_integer()}).

-doc """
The parts of a multipart/form-data request, from its body or its
body_file; `{error, not_multipart}` for a request that isn't one.
""".
-spec parse(twbs:request()) -> {ok, [part()]} | {error, term()}.
parse(Req = #{headers := Headers})
->
	ContentType = case lists:keyfind(<<"content-type">>, 1, Headers) of
		{_, Value} -> Value;
		false -> <<>>
	end,
	parse(ContentType, Req)
.

-doc """
The Content-Type header's value given separately, for a body that came
some other way: Source is a request map, or the body itself.
""".
-spec parse(binary(), twbs:request() | binary()) -> {ok, [part()]} | {error, term()}.
parse(ContentType, Source)
->
	case boundary(ContentType) of
		{ok, Boundary} when is_binary(Source) -> parse_binary(Source, Boundary);
		{ok, Boundary} -> parse_source(Source, Boundary);
		error -> {error, not_multipart}
	end
.

parse_source(#{body_file := File}, Boundary) -> parse_file(File, Boundary);
parse_source(#{body := Body}, Boundary) -> parse_binary(Body, Boundary).

parse_binary(Body, Boundary)
->
	State = new(Boundary, memory),
	finish(feed(Body, State))
.

parse_file(File, Boundary)
->
	case file:open(File, [read, raw, binary]) of
		{ok, Fd}
		->
			Result = read_file(Fd, {ok, new(Boundary, File)}),
			_ = file:close(Fd),
			finish(Result);
		{error, Reason} -> {error, Reason}
	end
.

read_file(Fd, {ok, State})
->
	case file:read(Fd, ?CHUNK) of
		{ok, Data} -> read_file(Fd, feed(Data, State));
		eof -> {ok, State};
		{error, Reason} -> {error, Reason, State}
	end
;
read_file(_Fd, Error) -> Error.

new(Boundary, Store) -> #mp{delimiter = <<"\r\n--", Boundary/binary>>, store = Store}.

%% "multipart/form-data; boundary=xyz" -> {ok, <<"xyz">>}; quotes allowed.
boundary(ContentType)
->
	[Type | Params] = [twbs_text:trim(Part) || Part <- binary:split(ContentType, <<";">>, [global])],
	case twbs_text:lower(Type) of
		<<"multipart/", _/binary>>
		->
			case [Value || {<<"boundary">>, Value} <- [param(Param) || Param <- Params]] of
				[Boundary | _] when byte_size(Boundary) > 0, byte_size(Boundary) =< 70 -> {ok, Boundary};
				_ -> error
			end;
		_ -> error
	end
.

param(Param)
->
	case binary:split(Param, <<"=">>) of
		[Name, Value] -> {twbs_text:lower(twbs_text:trim(Name)), unquote(twbs_text:trim(Value))};
		[Name] -> {twbs_text:lower(twbs_text:trim(Name)), <<>>}
	end
.

unquote(<<"\"", Rest/binary>>)
->
	case binary:split(Rest, <<"\"">>) of
		[Value, _] -> binary:replace(Value, <<"\\\"">>, <<"\"">>, [global]);
		[Value] -> Value
	end
;
unquote(Value) -> Value.

%% ---------------------------------------------------------------------
%% The parser: fed the body a piece at a time, it moves through the
%% phases, keeping back what might be the start of a delimiter that the
%% next piece completes.
%% ---------------------------------------------------------------------

feed(Data, S = #mp{buffer = Buffer}) -> step(S#mp{buffer = <<Buffer/binary, Data/binary>>}).

step(S = #mp{phase = preamble, buffer = Buffer, delimiter = Delimiter})
->
	case binary:match(Buffer, Delimiter) of
		{Pos, Len} -> step(S#mp{phase = delimiter, buffer = rest(Buffer, Pos + Len)});
		nomatch -> {ok, S#mp{buffer = tail(Buffer, byte_size(Delimiter) - 1)}}
	end
;
%% Right after a delimiter: "--" ends the body, otherwise the rest of the
%% line (spaces at most) is skipped and a part's headers follow.
step(S = #mp{phase = delimiter, buffer = <<"--", _/binary>>}) -> {ok, S#mp{phase = epilogue, buffer = <<>>}};
step(S = #mp{phase = delimiter, buffer = Buffer})
->
	case binary:match(Buffer, <<"\r\n">>) of
		{Pos, 2} -> step(S#mp{phase = headers, buffer = rest(Buffer, Pos + 2)});
		nomatch when byte_size(Buffer) > 256 -> {error, bad_delimiter, S};
		nomatch -> {ok, S}
	end
;
step(S = #mp{phase = headers, buffer = <<"\r\n", Rest/binary>>}) -> start_part(<<>>, S#mp{buffer = Rest});
step(S = #mp{phase = headers, buffer = Buffer})
->
	case binary:match(Buffer, <<"\r\n\r\n">>) of
		{Pos, 4} -> start_part(binary:part(Buffer, 0, Pos), S#mp{buffer = rest(Buffer, Pos + 4)});
		nomatch when byte_size(Buffer) > ?MAX_PART_HEADERS -> {error, part_headers_too_large, S};
		nomatch -> {ok, S}
	end
;
step(S = #mp{phase = body, buffer = Buffer, delimiter = Delimiter})
->
	case binary:match(Buffer, Delimiter) of
		{Pos, Len}
		->
			case write(binary:part(Buffer, 0, Pos), S) of
				{ok, S1} -> step(end_part(S1#mp{phase = delimiter, buffer = rest(Buffer, Pos + Len)}));
				Error -> Error
			end;
		nomatch
		->
			Keep = byte_size(Delimiter) - 1,
			case byte_size(Buffer) > Keep of
				true
				->
					Ready = byte_size(Buffer) - Keep,
					write(binary:part(Buffer, 0, Ready), S#mp{buffer = rest(Buffer, Ready)});
				false -> {ok, S}
			end
	end
;
step(S = #mp{phase = epilogue}) -> {ok, S#mp{buffer = <<>>}}.

rest(Buffer, Pos) -> binary:part(Buffer, Pos, byte_size(Buffer) - Pos).

tail(Buffer, Keep) when byte_size(Buffer) =< Keep -> Buffer;
tail(Buffer, Keep) -> binary:part(Buffer, byte_size(Buffer), -Keep).

start_part(_HeaderBlock, S = #mp{count = Count}) when Count >= ?MAX_PARTS -> {error, too_many_parts, S};
start_part(HeaderBlock, S = #mp{store = Store, count = Count})
->
	Headers = part_headers(HeaderBlock),
	Params = binary:split(header(<<"content-disposition">>, Headers), <<";">>, [global]),
	Disposition = [param(Param) || Param <- Params],
	Name = proplists:get_value(<<"name">>, Disposition, <<>>),
	Part0 = #{name => Name, content_type => content_type(Headers), headers => Headers},
	Part = case lists:keyfind(<<"filename">>, 1, Disposition) of
		{_, FileName} -> Part0#{filename => FileName};
		false -> Part0
	end,
	case open_sink(Store, Part, Count) of
		{ok, Sink} -> step(S#mp{phase = body, part = Part, sink = Sink, count = Count + 1});
		{error, Reason} -> {error, Reason, S}
	end
.

part_headers(Block)
->
	[header_line(Line) || Line <- binary:split(Block, <<"\r\n">>, [global]), binary:match(Line, <<":">>) =/= nomatch]
.

header_line(Line)
->
	[Name, Value] = binary:split(Line, <<":">>),
	{twbs_text:lower(twbs_text:trim(Name)), twbs_text:trim(Value)}
.

header(Name, Headers)
->
	case lists:keyfind(Name, 1, Headers) of
		{_, Value} -> Value;
		false -> <<>>
	end
.

content_type(Headers)
->
	case header(<<"content-type">>, Headers) of
		<<>> -> <<"text/plain">>;
		Type -> Type
	end
.

%% Parts of a body file that have a filename go to a file of their own:
%% the body file's name plus ".part1", ".part2" and so on.
open_sink(File, #{filename := _}, Count) when File =/= memory
->
	Path = unicode:characters_to_binary([File, ".part", integer_to_list(Count + 1)]),
	case file:open(Path, [write, raw, binary]) of
		{ok, Fd} -> {ok, {file, Fd, Path, 0}};
		{error, Reason} -> {error, Reason}
	end
;
open_sink(_Store, _Part, _Count) -> {ok, {memory, [], 0}}.

write(<<>>, S) -> {ok, S};
write(Data, S = #mp{sink = {memory, Acc, Size}, store = Store})
->
	New = Size + byte_size(Data),
	case Store =/= memory andalso New > ?MAX_FIELD of
		true -> {error, field_too_large, S};
		false -> {ok, S#mp{sink = {memory, [Data | Acc], New}}}
	end
;
write(Data, S = #mp{sink = {file, Fd, Path, Size}})
->
	case file:write(Fd, Data) of
		ok -> {ok, S#mp{sink = {file, Fd, Path, Size + byte_size(Data)}}};
		{error, Reason} -> {error, Reason, S}
	end
.

end_part(S = #mp{part = Part, sink = Sink, parts = Parts})
->
	Body = case Sink of
		{memory, Acc, _Size} -> iolist_to_binary(lists:reverse(Acc));
		{file, Fd, Path, Size}
		->
			_ = file:close(Fd),
			{file, Path, Size}
	end,
	S#mp{part = #{}, sink = none, parts = [Part#{body => Body} | Parts]}
.

%% A body that ends before its closing delimiter is an error, and any part
%% files made so far are removed.
finish({ok, #mp{phase = epilogue, parts = Parts}}) -> {ok, lists:reverse(Parts)};
finish({ok, S}) -> finish({error, incomplete, S});
finish({error, Reason, S}) -> cleanup(S), {error, Reason}.

cleanup(#mp{sink = Sink, parts = Parts})
->
	close_sink(Sink),
	_ = [file:delete(Path) || #{body := {file, Path, _}} <- Parts],
	ok
.

close_sink({file, Fd, Path, _Size})
->
	_ = file:close(Fd),
	_ = file:delete(Path),
	ok
;
close_sink(_Sink) -> ok.
