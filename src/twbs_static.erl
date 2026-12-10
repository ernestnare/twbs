-module(twbs_static).

-moduledoc """
Static files, and gzip for them and for handler answers.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([compress/3, method_not_allowed/2, serve_static/5]).

-include("../include/twbs.hrl").
-include_lib("kernel/include/file.hrl").

%% ---------------------------------------------------------------------
%% Static files
%% ---------------------------------------------------------------------

serve_static(Req = #{method := Method, path := RawPath}, Segments, DocRoot, Fmt, Ttl)
	when Method =:= 'GET'; Method =:= 'HEAD'
->
	Slash = binary:last(RawPath) =:= $/,
	case cached_lookup(DocRoot, Segments, Slash, Ttl) of
		forbidden -> twbs_http:error_page(403, Fmt);
		redirect -> {301, [{"Location", [local(RawPath), "/", query_part(maps:get(query_string, Req))]}], <<>>};
		{status, Status} -> twbs_http:error_page(Status, Fmt);
		File -> file_response(File, maps:get(headers, Req), Fmt)
	end
;
serve_static(#{method := Method}, _Segments, _DocRoot, Fmt, _Ttl) -> method_not_allowed(Method, Fmt).

%% ---------------------------------------------------------------------
%% Finding the file. On Windows every look at the disk costs half a
%% millisecond or more, and a request takes several (each folder on the
%% way checked for links, the file's size and date, opening it), so the
%% outcome is kept for file_cache ms, with the contents of small files.
%% ---------------------------------------------------------------------

cached_lookup(DocRoot, Segments, Slash, 0) -> lookup(DocRoot, Segments, Slash);
cached_lookup(DocRoot, Segments, Slash, Ttl)
->
	Key = {DocRoot, Segments, Slash},
	Now = erlang:monotonic_time(millisecond),
	case catch ets:lookup(?FILES, Key) of
		[{_, Expires, Found}] when Expires > Now -> Found;
		[{_, Expires, Stale}]
		->
			%% Only the first to find it stale looks again; the others go on
			%% with the old answer meanwhile, instead of all going to the disk
			%% at once.
			case claim(Key, Expires, Now + Ttl) of
				true -> refresh(Key, DocRoot, Segments, Slash, Now + Ttl);
				false -> Stale
			end;
		_ -> refresh(Key, DocRoot, Segments, Slash, Now + Ttl)
	end
.

refresh(Key, DocRoot, Segments, Slash, Expires)
->
	Found = lookup(DocRoot, Segments, Slash),
	remember(Key, Expires, Found),
	Found
.

%% Moves the entry's expiry on, if no one else has since it was read.
claim(Key, Expires, Next)
->
	Spec = [{{'$1', Expires, '$2'}, [{'=:=', '$1', {const, Key}}], [{{'$1', Next, '$2'}}]}],
	case catch ets:select_replace(?FILES, Spec) of
		1 -> true;
		_ -> false
	end
.

%% A full cache starts over: simpler than tracking which entry is oldest,
%% and the busy files come straight back.
remember(Key, Expires, Found)
->
	case catch ets:info(?FILES, size) of
		Size when is_integer(Size), Size >= ?FILE_CACHE_SIZE -> catch ets:delete_all_objects(?FILES);
		_ -> ok
	end,
	_ = (catch ets:insert(?FILES, {Key, Expires, Found})),
	ok
.

%% forbidden, redirect, {status, 404 | 403 | 500}, or the file:
%% {file, Path, Size, MTime, Contents | none}.
%%
%% A folder asked for without its trailing slash (/guide for www/guide/)
%% is redirected to /guide/, so relative links in its index.html resolve
%% inside it rather than one level up.
lookup(DocRoot, Segments, Slash)
->
	case lists:all(fun safe_segment/1, Segments) andalso walk(DocRoot, Segments) of
		false -> forbidden;
		missing -> {status, 404};
		true
		->
			Path = filename:join([DocRoot | Segments]),
			case {filelib:is_dir(Path), Slash} of
				{true, false} -> redirect;
				{true, true} -> file_entry(filename:join(Path, "index.html"));
				{false, _} -> file_entry(Path)
			end
	end
.

%% "///guide" -> "/guide": a Location that starts with two slashes names
%% another host (browsers read "//guide/" as https://guide/).
local(<<"/", Rest/binary>>) -> local(Rest);
local(Path) -> <<"/", Path/binary>>.

query_part(<<>>) -> "";
query_part(Query) -> ["?", Query].

%% Every folder and file on the way down from DocRoot must be real (a
%% symbolic link or a Windows junction could lead anywhere on the disk),
%% and named exactly as asked. On Windows and macOS the file system
%% ignores case and Windows also answers to 8.3 short names, so /PRIVATE or
%% /PRIVAT~1 would reach www/private past an auth prefix for /private, and
%% /ENV~1 would reach .env past the hidden-file rule: there a name must be
%% one the folder lists, letter for letter. true, false (a link), or
%% missing; parts missing on Linux are left to file_entry/1 (404).
walk(_Dir, []) -> true;
walk(Dir, [Seg | Rest])
->
	Path = filename:join(Dir, Seg),
	case exact_name(Dir, Seg) andalso file:read_link_info(Path) of
		false -> missing;
		{ok, #file_info{type = symlink}} -> false;
		_ -> walk(Path, Rest)
	end
.

exact_name(Dir, Seg)
->
	case case_insensitive() of
		false -> true;
		true
		->
			case file:list_dir(Dir) of
				{ok, Names} -> lists:member(unicode:characters_to_list(Seg), Names);
				{error, _} -> false
			end
	end
.

case_insensitive()
->
	case os:type() of
		{win32, _} -> true;
		{unix, darwin} -> true;
		_ -> false
	end
.

%% 405 for a method HTTP defines, with the ones that would do; 501 for one
%% twbs doesn't know at all (RFC 9110, 9.1). Only known methods arrive as
%% atoms, and CONNECT never gets here.
method_not_allowed(Method, Fmt) when is_atom(Method)
->
	{405, Headers, Body} = twbs_http:error_page(405, Fmt),
	{405, [{"Allow", "GET, HEAD"} | Headers], Body}
;
method_not_allowed(_Method, Fmt) -> twbs_http:error_page(501, Fmt).

%% Refuse anything that could climb out of DocRoot: "..", drive letters,
%% backslashes, and slashes that came in encoded as %2F. Windows drops
%% trailing dots and spaces from names, so "..." or ".. " would act like
%% "..": refuse any segment that ends in one.
%%
%% Hidden files and folders (.env, .git, .htpasswd) are refused too, except
%% .well-known, which certificate checks and security.txt use.
safe_segment(<<".well-known">>) -> true;
safe_segment(<<".", _/binary>>) -> false;
safe_segment(Seg)
->
	Last = binary:last(Seg),
	Last =/= $. andalso Last =/= $\s
		andalso binary:match(Seg, [<<"/">>, <<"\\">>, <<":">>, <<0>>]) =:= nomatch
.

%% read_link_info, not read_file_info: an index.html that is a link counts
%% as a link too.
file_entry(File)
->
	case file:read_link_info(File, [{time, posix}]) of
		{ok, #file_info{type = regular, size = Size, mtime = MTime}} -> {file, File, Size, MTime, contents(File, Size)};
		{ok, #file_info{type = symlink}} -> forbidden;
		{ok, _NotAFile} -> {status, 404};
		{error, Reason} when Reason =:= enoent; Reason =:= enotdir; Reason =:= einval -> {status, 404};
		{error, eacces} -> {status, 403};
		{error, _} -> {status, 500}
	end
.

%% Small files are read whole, so serving them again needs no disk at all.
contents(File, Size) when Size =< ?SMALL_FILE
->
	case file:read_file(File) of
		{ok, Data} when byte_size(Data) =:= Size -> Data;
		_ -> none
	end
;
contents(_File, _Size) -> none.

%% The ETag and Last-Modified come from the file's size and modification
%% time, so they change whenever the file does. Cache-Control: no-cache
%% lets browsers keep a copy but ask each time; the answer is usually a
%% short 304.
file_response(Found = {file, File, Size, MTime, _Contents}, Headers, Fmt)
->
	Type = content_type(File),
	Gzip = wants_gzip(Type, Size, Headers),
	ETag = etag(Size, MTime, Gzip),
	%% A file dated in the future (a clock that was wrong, an unpacked
	%% archive) is sent as changed now (RFC 9110, 8.8.2.1).
	Modified = min(MTime, erlang:system_time(second)),
	Vary = case compressible(Type) of
		true -> [{"Vary", "Accept-Encoding"}];
		false -> []
	end,
	Cache = [{"ETag", ETag}, {"Last-Modified", twbs_http:http_date(Modified)}, {"Cache-Control", "no-cache"} | Vary],
	case {precondition(Headers, ETag, Modified), Gzip} of
		{failed, _} -> twbs_http:error_page(412, Fmt);
		{not_modified, _} -> {304, Cache, <<>>};
		{ok, true} -> gzip_response(Found, Type, Cache, Fmt);
		{ok, false} -> plain_response(Found, Type, Cache, ETag, Headers)
	end
.

%% In the order of RFC 9110, 13.2.2: If-Match, else If-Unmodified-Since,
%% can fail the request with 412; then If-None-Match, else
%% If-Modified-Since, can make it a 304.
precondition(Headers, ETag, Modified)
->
	case may_go_ahead(Headers, ETag, Modified) of
		false -> failed;
		true
		->
			case not_modified(Headers, ETag, Modified) of
				true -> not_modified;
				false -> ok
			end
	end
.

%% If-Match compares strongly: a W/ tag never matches (RFC 9110, 13.1.1).
may_go_ahead(Headers, ETag, Modified)
->
	case twbs_conn:header(<<"if-match">>, Headers) of
		undefined
		->
			case twbs_http:parse_http_date(twbs_conn:header(<<"if-unmodified-since">>, Headers)) of
				{ok, Since} -> Modified =< Since;
				error -> true
			end;
		Tags
		->
			Wanted = [twbs_text:trim(Tag) || Tag <- binary:split(Tags, <<",">>, [global])],
			lists:member(<<"*">>, Wanted) orelse lists:member(ETag, Wanted)
	end
.

%% Read whole and compressed: only text files up to ?GZIP_MAX get here.
%% Compressing a megabyte takes up to a tenth of a second, which a client
%% could ask for over and over, so each version of a file (its size and
%% modification time) is compressed once and kept.
gzip_response(Found = {file, File, Size, MTime, _Contents}, Type, Cache, Fmt)
->
	Key = {File, Size, MTime},
	case catch ets:lookup(?GZIPS, Key) of
		[{_, Gzipped}] -> gzipped(Type, Cache, Gzipped);
		_
		->
			case file_data(Found) of
				{ok, Data}
				->
					Gzipped = zlib:gzip(Data),
					keep_gzipped(Key, byte_size(Data) =:= Size, Gzipped),
					gzipped(Type, Cache, Gzipped);
				error -> twbs_http:error_page(500, Fmt)
			end
	end
.

gzipped(Type, Cache, Gzipped) -> {200, [{"Content-Type", Type}, {"Content-Encoding", "gzip"} | Cache], Gzipped}.

file_data({file, _File, _Size, _MTime, Data}) when is_binary(Data) -> {ok, Data};
file_data({file, File, _Size, _MTime, none})
->
	case file:read_file(File) of
		{ok, Data} -> {ok, Data};
		{error, _} -> error
	end
.

%% Kept only when the file still has the size it was looked up with, so a
%% file caught while being written isn't remembered under the old key. A
%% full cache starts over, like the lookups'.
keep_gzipped(_Key, false, _Gzipped) -> ok;
keep_gzipped(Key, true, Gzipped)
->
	Bytes = byte_size(Gzipped),
	case catch ets:update_counter(?GZIPS, bytes, Bytes, {bytes, 0}) of
		Total when is_integer(Total), Total > ?GZIP_CACHE
		->
			_ = (catch ets:delete_all_objects(?GZIPS)),
			_ = (catch ets:insert(?GZIPS, [{bytes, Bytes}, {Key, Gzipped}])),
			ok;
		Total when is_integer(Total)
		->
			_ = (catch ets:insert(?GZIPS, {Key, Gzipped})),
			ok;
		_ -> ok
	end
.

%% Streamed from the file: all of it, or the one range asked for.
plain_response({file, File, Size, _MTime, Contents}, Type, Cache, ETag, Headers)
->
	Base = [{"Content-Type", Type}, {"Accept-Ranges", "bytes"} | Cache],
	case range(Headers, Size, ETag) of
		full -> {200, Base, body(File, Contents, 0, Size)};
		{From, To}
		->
			ContentRange = io_lib:format("bytes ~B-~B/~B", [From, To, Size]),
			{206, [{"Content-Range", ContentRange} | Base], body(File, Contents, From, To - From + 1)};
		unsatisfiable -> {416, [{"Content-Range", io_lib:format("bytes */~B", [Size])} | Base], <<>>}
	end
.

%% From memory when the file is in the cache, else streamed from disk.
body(File, none, Offset, Length) -> {file, File, Offset, Length};
body(_File, Contents, Offset, Length) -> binary:part(Contents, Offset, Length).

etag(Size, MTime, Gzip)
->
	Suffix = case Gzip of
		true -> "-gz";
		false -> ""
	end,
	iolist_to_binary(io_lib:format("\"~.16b-~.16b~s\"", [Size, MTime, Suffix]))
.

%% If-None-Match wins over If-Modified-Since (RFC 9110, 13.2.2).
not_modified(Headers, ETag, Modified)
->
	case twbs_conn:header(<<"if-none-match">>, Headers) of
		undefined
		->
			case twbs_http:parse_http_date(twbs_conn:header(<<"if-modified-since">>, Headers)) of
				{ok, Since} -> Modified =< Since;
				error -> false
			end;
		Tags
		->
			Wanted = [weak_free(twbs_text:trim(Tag)) || Tag <- binary:split(Tags, <<",">>, [global])],
			lists:member(<<"*">>, Wanted) orelse lists:member(ETag, Wanted)
	end
.

%% W/"abc" and "abc" are the same tag for If-None-Match.
weak_free(<<"W/", Tag/binary>>) -> Tag;
weak_free(Tag) -> Tag.

%% A single "bytes=From-To", "bytes=From-" or "bytes=-Last". Several ranges,
%% other units, a malformed header, or an If-Range for an older version of
%% the file all mean: send the whole file.
range(Headers, Size, ETag)
->
	case {twbs_conn:header(<<"range">>, Headers), twbs_conn:header(<<"if-range">>, Headers)} of
		{undefined, _} -> full;
		{Range, IfRange} when IfRange =:= undefined; IfRange =:= ETag -> parse_range(Range, Size);
		_ -> full
	end
.

%% The unit's name is compared without case (RFC 9110, 14.1).
parse_range(Range, Size)
->
	case binary:split(Range, <<"=">>) of
		[Unit, Spec] -> bytes_range(twbs_text:lower(twbs_text:trim(Unit)), Spec, Size);
		_ -> full
	end
.

bytes_range(<<"bytes">>, Spec, Size)
->
	case binary:split(Spec, <<"-">>) of
		[From, To] -> byte_range(range_number(From), range_number(To), Size);
		_ -> full
	end
;
bytes_range(_Unit, _Spec, _Size) -> full.

range_number(<<>>) -> none;
range_number(Text)
->
	try binary_to_integer(twbs_text:trim(Text)) of
		N when N >= 0 -> N;
		_ -> bad
	catch
		error:badarg -> bad
	end
.

byte_range(bad, _To, _Size) -> full;
byte_range(_From, bad, _Size) -> full;
byte_range(none, none, _Size) -> full;
byte_range(none, _Last, 0) -> unsatisfiable;
byte_range(none, 0, _Size) -> unsatisfiable;
byte_range(none, Last, Size) -> {max(0, Size - Last), Size - 1};
byte_range(From, _To, Size) when From >= Size -> unsatisfiable;
byte_range(From, none, Size) -> {From, Size - 1};
byte_range(From, To, _Size) when To < From -> full;
byte_range(From, To, Size) -> {From, min(To, Size - 1)}.

wants_gzip(Type, Size, Headers)
->
	compressible(Type) andalso Size >= ?GZIP_MIN andalso Size =< ?GZIP_MAX
		andalso twbs_conn:header(<<"range">>, Headers) =:= undefined
		andalso accepts_gzip(twbs_conn:header(<<"accept-encoding">>, Headers))
.

compressible("text/" ++ _) -> true;
compressible("application/json" ++ _) -> true;
compressible("application/yaml" ++ _) -> true;
compressible("image/svg+xml" ++ _) -> true;
compressible("application/xml" ++ _) -> true;
compressible("application/wasm" ++ _) -> true;
compressible("application/manifest+json" ++ _) -> true;
compressible(_Type) -> false.

-doc """
A handler's answer of 1 KB or more in a text type is gzipped
for clients that accept it, unless the handler encoded it itself. A
strong ETag becomes weak: the bytes sent differ from the handler's.
""".
compress(Response = {Status, RespHeaders, Body}, Headers, true)
	when is_binary(Body), byte_size(Body) >= ?GZIP_MIN, Status =/= 206
->
	Type = response_header(<<"content-type">>, RespHeaders),
	Plain = response_header(<<"content-encoding">>, RespHeaders) =:= undefined,
	case Plain andalso Type =/= undefined andalso compressible(Type) of
		false -> Response;
		true
		->
			Vary = {"Vary", "Accept-Encoding"},
			case accepts_gzip(twbs_conn:header(<<"accept-encoding">>, Headers)) of
				true
				->
					Gzipped = [{"Content-Encoding", "gzip"}, Vary | [weak_etag(Header) || Header <- RespHeaders]],
					{Status, Gzipped, zlib:gzip(Body)};
				false -> {Status, [Vary | RespHeaders], Body}
			end
	end
;
compress(Response, _Headers, _Compress) -> Response.

%% The value of a header a handler set, as a lower case string.
response_header(Name, RespHeaders)
->
	case [Value || {Key, Value} <- RespHeaders, twbs_conn:header_key(Key) =:= Name] of
		[Value | _] -> binary_to_list(twbs_text:lower(Value));
		[] -> undefined
	end
.

weak_etag(Header = {Name, Value})
->
	case {twbs_conn:header_key(Name), iolist_to_binary(Value)} of
		{<<"etag">>, <<"W/", _/binary>>} -> Header;
		{<<"etag">>, ETag} -> {Name, <<"W/", ETag/binary>>};
		_ -> Header
	end
.

%% "gzip, deflate, br" or "gzip;q=0.8" yes; "gzip;q=0" or "identity" no.
accepts_gzip(undefined) -> false;
accepts_gzip(Value) -> lists:any(fun is_gzip/1, binary:split(twbs_text:lower(Value), <<",">>, [global])).

is_gzip(Coding)
->
	case [twbs_text:trim(Part) || Part <- binary:split(Coding, <<";">>, [global])] of
		[Name | Params] when Name =:= <<"gzip">>; Name =:= <<"*">> -> not quality_zero(Params);
		_ -> false
	end
.

quality_zero(Params) -> lists:member(Params, [[<<"q=0">>], [<<"q=0.0">>], [<<"q=0.00">>], [<<"q=0.000">>]]).

content_type(File) -> mime(twbs_text:lower(extension(File))).

%% The extension as bytes: the path's segments are whatever the client
%% sent, not always UTF-8.
extension(File)
->
	case filename:extension(File) of
		Ext when is_binary(Ext) -> Ext;
		Ext -> unicode:characters_to_binary(Ext)
	end
.

mime(<<".html">>) -> "text/html; charset=utf-8";
mime(<<".htm">>) -> "text/html; charset=utf-8";
mime(<<".css">>) -> "text/css; charset=utf-8";
mime(<<".js">>) -> "text/javascript; charset=utf-8";
mime(<<".mjs">>) -> "text/javascript; charset=utf-8";
mime(<<".map">>) -> "application/json";
mime(<<".webmanifest">>) -> "application/manifest+json";
mime(<<".wasm">>) -> "application/wasm";
mime(<<".xml">>) -> "application/xml";
mime(<<".csv">>) -> "text/csv; charset=utf-8";
mime(<<".md">>) -> "text/markdown; charset=utf-8";
mime(<<".pdf">>) -> "application/pdf";
mime(<<".zip">>) -> "application/zip";
mime(<<".woff2">>) -> "font/woff2";
mime(<<".woff">>) -> "font/woff";
mime(<<".ttf">>) -> "font/ttf";
mime(<<".otf">>) -> "font/otf";
mime(<<".avif">>) -> "image/avif";
mime(<<".mp4">>) -> "video/mp4";
mime(<<".webm">>) -> "video/webm";
mime(<<".mp3">>) -> "audio/mpeg";
mime(<<".ogg">>) -> "audio/ogg";
mime(<<".wav">>) -> "audio/wav";
mime(<<".json">>) -> "application/json";
mime(<<".txt">>) -> "text/plain; charset=utf-8";
mime(<<".yaml">>) -> "application/yaml";
mime(<<".yml">>) -> "application/yaml";
mime(<<".svg">>) -> "image/svg+xml";
mime(<<".png">>) -> "image/png";
mime(<<".jpg">>) -> "image/jpeg";
mime(<<".jpeg">>) -> "image/jpeg";
mime(<<".gif">>) -> "image/gif";
mime(<<".webp">>) -> "image/webp";
mime(<<".ico">>) -> "image/x-icon";
mime(_) -> "application/octet-stream".
