-module(twbs_router).

-moduledoc """
Routing: built-in pages, rate limits, CORS preflight and auth, then
handler modules or static files. Also uploads, the redirect to HTTPS
and calling handlers in a worker process.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([default_upload_dir/0, dispatch/2, match/2, openapi_path/1, rank/1, route_key/1, route_list/1, route_path/1,
	stale_after/1, sweep_uploads/2]).

%% Started or called through ?MODULE, so that running processes move on to
%% newly loaded code.
-export([handler_worker/5]).

-include("../include/twbs.hrl").
-include_lib("kernel/include/file.hrl").

%% ---------------------------------------------------------------------
%% Routing: handler modules first, then static files
%% ---------------------------------------------------------------------

-doc """
Only plain HTTP is redirected: behind a proxy that says the request came
in over HTTPS, redirecting would loop forever.
""".
dispatch(#{method := 'OPTIONS', path := <<"*">>}, _Ctx) -> {200, [{"Allow", ?SERVER_METHODS}], <<>>};
dispatch(#{path := <<"*">>, headers := Headers}, _Ctx) -> twbs_http:error_page(400, twbs_http:error_format(Headers));
%% CONNECT asks for a tunnel, which only a proxy makes.
dispatch(#{method := <<"CONNECT">>, headers := Headers}, _Ctx)
->
	twbs_http:error_page(501, twbs_http:error_format(Headers))
;
dispatch(Req, Ctx) -> dispatch_host(Req, for_host(Req, Ctx)).

dispatch_host(Req = #{scheme := http}, #{redirect := TlsPort}) when is_integer(TlsPort)
->
	redirect_to_https(Req, TlsPort)
;
dispatch_host(#{path := undefined, headers := Headers}, _Ctx)
->
	twbs_http:error_page(400, twbs_http:error_format(Headers))
;
dispatch_host(Req = #{path := Path, headers := Headers}, Ctx)
->
	Fmt = twbs_http:error_format(Headers),
	case decode_path(Path) of
		{ok, Segments} -> dispatch_path(Req, Segments, Ctx, Fmt);
		error -> twbs_http:error_page(400, Fmt)
	end
.

%% A host of the hosts option has its own routes, and may have its own
%% docroot, auth and cache_control; every other host gets the top-level
%% ones. An exact name wins over a *. pattern, and a longer pattern over a
%% shorter one.
for_host(_Req, Ctx = #{hosts := Hosts}) when map_size(Hosts) =:= 0 -> Ctx#{host => default};
for_host(#{headers := Headers}, Ctx = #{hosts := Hosts})
->
	Name = twbs_text:lower(host_name(twbs_conn:header(<<"host">>, Headers))),
	case pick_host(Name, Hosts) of
		{Key, Settings} -> (maps:merge(Ctx, Settings))#{host => Key};
		none -> Ctx#{host => default}
	end
.

pick_host(Name, Hosts)
->
	case maps:find(Name, Hosts) of
		{ok, Settings} -> {Name, Settings};
		error
		->
			Wildcards = [{byte_size(Key), Key, Suffix} || Key = <<"*", Suffix/binary>> <- maps:keys(Hosts)],
			Patterns = [{Size, Key} || {Size, Key, Suffix} <- Wildcards, ends_with(Name, Suffix)],
			case lists:reverse(lists:sort(Patterns)) of
				[{_, Key} | _] -> {Key, maps:get(Key, Hosts)};
				[] -> none
			end
	end
.

ends_with(Name, Suffix)
->
	byte_size(Name) > byte_size(Suffix) andalso binary:part(Name, byte_size(Name), -byte_size(Suffix)) =:= Suffix
.

%% In order: /healthz (never rate limited), the rate limit, CORS preflight,
%% the middleware, auth, then /metrics, /openapi.json and /docs, routes and
%% static files. The built-in pages come after auth, so an auth prefix
%% covers them as it would a route.
dispatch_path(Req = #{method := Method}, Segments, Ctx = #{rate_limit := Rate}, Fmt)
->
	case twbs_openapi:builtin(Segments, Ctx) of
		{ok, health} -> twbs_openapi:serve_builtin(Method, health, Ctx, Fmt);
		_
		->
			case twbs_limits:rate_check(maps:get(client, Req, undefined), Rate) of
				ok -> dispatch_allowed(Req, Ctx, Fmt);
				{limited, Wait} -> twbs_limits:too_many_requests(maps:get(client, Req, undefined), Wait, requests, Fmt)
			end
	end
.

dispatch_allowed(Req = #{headers := Headers}, Ctx = #{cors := Cors}, Fmt)
->
	case twbs_cors:is_preflight(Req, Cors) of
		true -> twbs_cors:preflight_response(Headers, Cors);
		false -> through(Req, maps:get(middleware, Ctx), Ctx, Fmt)
	end
.

%% ---------------------------------------------------------------------
%% Middleware (twbs_middleware.erl): the request goes through each one's
%% request/2 in order, then auth and routing; the answer comes back
%% through response/3 in reverse. One that stops the request answers it,
%% and only those before it see that answer.
%% ---------------------------------------------------------------------

through(Req, [], Ctx, Fmt) -> routed(Req, Ctx, Fmt);
through(Req, [{Module, Opts} | Rest], Ctx, Fmt)
->
	case request_hook(Module, Req, Opts) of
		{continue, Next} -> response_hook(Module, Next, through(Next, Rest, Ctx, Fmt), Opts, Fmt);
		{stop, Response} -> Response;
		{failed, Class, Reason, Stack} -> handler_failed(Module, Class, Reason, Stack, Fmt)
	end
.

request_hook(Module, Req, Opts)
->
	case exported(Module, request, 2) of
		true
		->
			try
				hook_result(Module:request(Req, Opts))
			catch
				Class:Reason:Stack -> {failed, Class, Reason, Stack}
			end;
		false -> {continue, Req}
	end
.

%% What a response hook gets may hold a static file ({file, ...}) as its
%% body, which handlers can't return; passing it on is fine.
hook_response(Response = {Status, Headers, {file, _, _, _}}) when is_integer(Status), is_list(Headers)
->
	ok = check_headers(Headers),
	Response
;
hook_response(Response) -> check_response(Response).

%% function_exported/3 says false for a module that isn't loaded yet.
exported(Module, Function, Arity)
->
	erlang:function_exported(Module, Function, Arity)
		orelse code:ensure_loaded(Module) =:= {module, Module} andalso erlang:function_exported(Module, Function, Arity)
.

hook_result({continue, Next}) when is_map(Next) -> {continue, Next};
hook_result({stop, Response}) -> {stop, check_response(Response)};
hook_result(Other) -> error({bad_middleware_return, Other}).

response_hook(Module, Req, Response, Opts, Fmt)
->
	case exported(Module, response, 3) of
		true
		->
			try
				hook_response(Module:response(Req, Response, Opts))
			catch
				Class:Reason:Stack -> handler_failed(Module, Class, Reason, Stack, Fmt)
			end;
		false -> Response
	end
.

%% After the middleware, which may have changed the path: auth for the
%% path as it is now, then the built-in pages, routes and static files.
routed(Req = #{path := Path, method := Method}, Ctx, Fmt)
->
	case decode_path(Path) of
		{ok, Segments}
		->
			case {twbs_auth:check_auth(Req, Segments, Ctx, Fmt), twbs_openapi:builtin(Segments, Ctx)} of
				{ok, {ok, Page}} -> twbs_openapi:serve_builtin(Method, Page, Ctx, Fmt);
				{ok, _} -> route_or_static(Req, Segments, Ctx, Fmt);
				{Refused, _} -> Refused
			end;
		error -> twbs_http:error_page(400, Fmt)
	end
.

route_or_static(Req = #{method := Method, headers := Headers}, Segments, Ctx, Fmt)
->
	#{docroot := DocRoot, limits := Limits, compress := Compress} = Ctx,
	case find_route(maps:get(host, Ctx, default), Segments) of
		{ok, Module, Bindings, PathInfo}
		->
			case receive_upload(Req, Limits, maps:get(upload_dir, Ctx)) of
				{ok, Received}
				->
					HandlerReq = Received#{
						method := handler_method(Method),
						path_info => PathInfo,
						bindings => Bindings},
					Response = run_handler(Module, HandlerReq, Fmt, Ctx),
					remove_upload(Received),
					twbs_static:compress(Response, Headers, Compress);
				{error, Status} -> twbs_http:error_page(Status, Fmt)
			end;
		none when is_map_key(upload, Req) -> twbs_http:error_page(413, Fmt);
		none
		->
			Static = twbs_static:serve_static(Req, Segments, DocRoot, Fmt, maps:get(file_cache, Ctx)),
			cache_control(Static, Segments, Ctx)
	end
.

%% The first cache_control rule that fits the file's path replaces the
%% no-cache that static files get by default; error pages keep theirs.
cache_control(Response, _Segments, #{cache_control := []}) -> Response;
cache_control(Response = {Status, Headers, Body}, Segments, #{cache_control := Rules})
	when Status =:= 200; Status =:= 206; Status =:= 304
->
	Path = iolist_to_binary(["/" | lists:join("/", Segments)]),
	case [Value || {Pattern, Value} <- Rules, cache_rule_fits(Pattern, Path)] of
		[Value | _]
		->
			Others = [Header || Header = {Name, _} <- Headers, twbs_conn:header_key(Name) =/= <<"cache-control">>],
			{Status, [{"Cache-Control", Value} | Others], Body};
		[] -> Response
	end
;
cache_control(Response, _Segments, _Ctx) -> Response.

cache_rule_fits({prefix, Prefix}, Path) -> binary:longest_common_prefix([Prefix, Path]) =:= byte_size(Prefix);
cache_rule_fits({suffix, Ext}, Path)
->
	Size = byte_size(Ext),
	byte_size(Path) >= Size andalso twbs_text:lower(binary:part(Path, byte_size(Path), -Size)) =:= Ext
.

%% ---------------------------------------------------------------------
%% Uploads: a body over max_body (up to max_upload) is written to a temp
%% file once the request has reached a handler, which gets its name as
%% body_file. The file, and any part files twbs_multipart made next to
%% it, are deleted after the handler answers.
%% ---------------------------------------------------------------------

receive_upload(Req = #{upload := {Conn, Len}, headers := Headers}, #{body_timeout := Timeout}, Dir)
->
	case private_dir(Dir) of
		ok -> spool_upload(Req, Conn, Len, Headers, Timeout, upload_file(Dir));
		{error, Reason}
		->
			logger:error("twbs: upload_dir ~ts can't be used: ~p", [Dir, Reason], ?LOG),
			{error, 500}
	end
;
receive_upload(Req, _Limits, _Dir) -> {ok, Req}.

spool_upload(Req, Conn, Len, Headers, Timeout, File)
->
	case file:open(File, [write, raw, binary]) of
		{ok, Fd}
		->
			_ = twbs_conn:send_continue(Conn, maps:get(version, Req), Headers),
			_ = twbs_conn:sock_setopts(Conn, [{packet, raw}]),
			Result = spool(Conn, Fd, Len, twbs_conn:deadline(Timeout)),
			_ = file:close(Fd),
			case Result of
				ok -> {ok, maps:remove(upload, Req#{body_file => File})};
				{error, Status}
				->
					_ = file:delete(File),
					{error, Status}
			end;
		{error, Reason}
		->
			logger:error("twbs: can't write upload file ~ts: ~p", [File, Reason], ?LOG),
			{error, 500}
	end
.

%% Uploads may hold anything, so their folder must be this user's alone.
%% On Linux and macOS a folder in a place others can write to (as /tmp
%% is) could have been made, or linked elsewhere, by another user, to read
%% or swap the uploads: it must be a real folder, and setting it to 0700
%% only works for its owner. Windows keeps the default, in the user's own
%% AppData, private through its permissions.
private_dir(Dir)
->
	_ = filelib:ensure_dir(filename:join(Dir, "x")),
	case {os:type(), file:read_link_info(Dir)} of
		{_, {ok, #file_info{type = symlink}}} -> {error, symlink};
		{_, {ok, #file_info{type = directory}}} -> owner_only(os:type(), Dir);
		{_, {ok, _}} -> {error, not_a_folder};
		{_, {error, Reason}} -> {error, Reason}
	end
.

owner_only({win32, _}, _Dir) -> ok;
owner_only(_Unix, Dir) -> file:change_mode(Dir, 8#700).

%% Exactly Left bytes, so nothing after the body ends up in the file.
spool(_Conn, _Fd, 0, _Deadline) -> ok;
spool(Conn, Fd, Left, Deadline)
->
	case twbs_conn:sock_recv(Conn, min(Left, ?FILE_CHUNK), twbs_conn:time_left(Deadline)) of
		{ok, Data}
		->
			case file:write(Fd, Data) of
				ok -> spool(Conn, Fd, Left - byte_size(Data), Deadline);
				{error, _} -> {error, 500}
			end;
		{error, timeout} -> {error, 408};
		{error, _} -> {error, 400}
	end
.

%% Random, so no one can guess the next upload's name.
upload_file(Dir)
->
	Name = "upload_" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)),
	filename:join(Dir, Name)
.

-doc """
The user's own cache folder, never a shared one such as /tmp:
~/.cache/twbs/uploads, ~/Library/Caches/twbs/uploads, or
%LOCALAPPDATA%\twbs\Cache\uploads.
""".
default_upload_dir() -> filename:join(filename:basedir(user_cache, "twbs"), "uploads").

-doc """
A file in use is written to, or handed to a handler, within body_timeout
plus handler_timeout; older ones were left by a VM that went down in
the middle of an upload. At least an hour, as another twbs on the same
folder may have longer limits.
""".
stale_after(#{limits := #{body_timeout := Body, handler_timeout := Handler}}) -> max(?STALE_UPLOAD, Body + Handler).

-doc """
Only upload_* files (part files included) are touched, so an upload_dir
shared with other files is safe.
""".
sweep_uploads(Dir, Age)
->
	Oldest = erlang:system_time(second) - Age div 1000,
	Files = filelib:wildcard(filename:join(Dir, "upload_*")),
	Stale = [File || File <- Files, modified(File) < Oldest],
	_ = [file:delete(File) || File <- Stale],
	case Stale of
		[] -> ok;
		_ -> logger:notice("twbs: removed ~B forgotten upload files from ~ts", [length(Stale), Dir], ?LOG)
	end
.

modified(File)
->
	case file:read_file_info(File, [{time, posix}]) of
		{ok, #file_info{mtime = MTime}} -> MTime;
		{error, _} -> infinity
	end
.

remove_upload(#{body_file := File})
->
	_ = [file:delete(Path) || Path <- [File | filelib:wildcard(File ++ ".part*")]],
	ok
;
remove_upload(_Req) -> ok.

%% With redirect on, plain HTTP only sends clients over to HTTPS: 301 for
%% GET and HEAD, 308 for other methods so they keep their method and body.
redirect_to_https(#{method := Method, path := Path, query_string := Query, headers := Headers}, TlsPort)
->
	Port = case TlsPort of
		443 -> "";
		_ -> [":", integer_to_list(TlsPort)]
	end,
	Target = case Path of
		undefined -> "/";
		_ -> Path
	end,
	QueryPart = case Query of
		<<>> -> "";
		_ -> ["?", Query]
	end,
	Status = case Method of
		'GET' -> 301;
		'HEAD' -> 301;
		_ -> 308
	end,
	Location = ["https://", host_name(twbs_conn:header(<<"host">>, Headers)), Port, Target, QueryPart],
	{Status, [{"Location", Location}], <<>>}
.

%% The Host header without its port, or localhost if it is missing or has
%% characters that don't belong in a host name. An IPv6 address keeps its
%% brackets: "[::1]:8080" -> "[::1]", "example.com:8080" -> "example.com".
host_name(undefined) -> "localhost";
host_name(Host)
->
	Name = case binary:split(Host, <<"]">>) of
		[V6, _] -> <<V6/binary, "]">>;
		[_] -> hd(binary:split(Host, <<":">>))
	end,
	case Name =/= <<>> andalso lists:all(fun host_char/1, binary_to_list(Name)) of
		true -> Name;
		false -> "localhost"
	end
.

host_char(C) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9 -> true;
host_char(C) -> lists:member(C, "-.[]:").

%% Split before decoding, so an encoded slash (%2F) stays inside its segment.
decode_path(Path)
->
	Segments = [decode_segment(Seg) || Seg <- binary:split(Path, <<"/">>, [global]), Seg =/= <<>>],
	case lists:all(fun is_binary/1, Segments) of
		true -> {ok, Segments};
		false -> error
	end
.

%% percent_decode/1 returns an error for a bad escape, but throws for raw
%% bytes that aren't UTF-8.
decode_segment(Segment)
->
	try
		uri_string:percent_decode(Segment)
	catch
		throw:_ -> error
	end
.

%% The longest route that matches wins; of two as long, the one with more
%% literal segments ("/users/me" beats "/users/:id").
find_route(Host, Segments)
->
	Routes = route_list(Host),
	Matches = [
		{rank(Key), Module, Bindings, Rest} || {Key, Module} <- Routes, {ok, Bindings, Rest} <- [match(Key, Segments)]],
	case lists:reverse(lists:keysort(1, Matches)) of
		[{_, Module, Bindings, PathInfo} | _] -> {ok, Module, Bindings, PathInfo};
		[] -> none
	end
.

-doc """
{ok, Bindings, Rest} when Key matches the start of Segments: literal
segments must be equal, and a :name segment takes any one segment.
""".
-spec match([binary() | {param, binary()}], [binary()]) -> {ok, #{binary() => binary()}, [binary()]} | nomatch.
match(Key, Segments) -> match(Key, Segments, #{}).

match([], Rest, Bindings) -> {ok, Bindings, Rest};
match([{param, Name} | Key], [Segment | Rest], Bindings) -> match(Key, Rest, Bindings#{Name => Segment});
match([Segment | Key], [Segment | Rest], Bindings) -> match(Key, Rest, Bindings);
match(_Key, _Segments, _Bindings) -> nomatch.

rank(Key) -> {length(Key), length([Segment || Segment <- Key, is_binary(Segment)])}.

-doc "The host's routes, or none while the server isn't running.".
route_list(Host)
->
	try ets:match_object(?ROUTES, {{Host, '_'}, '_'}) of
		Routes -> [{Key, Module} || {{_, Key}, Module} <- Routes]
	catch
		error:badarg -> []
	end
.

%% Handlers answer HEAD as if it were GET; send_response leaves out the body.
handler_method('HEAD') -> 'GET';
handler_method(Method) -> Method.

%% Validation runs inside the try too: if the handler's openapi/0 crashes,
%% the client gets a 500 and the shell shows why.
run_handler(Module, Req, Fmt, Ctx)
->
	#{validate := Validate, validate_responses := Check, limits := #{handler_timeout := Timeout}} = Ctx,
	try validate_request(Validate, Module, Req) of
		{ok, Extra} -> call_handler(Module, maps:merge(Req, Extra), Fmt, Timeout, Check);
		{reject, Response} -> Response
	catch
		Class:Reason:Stack -> handler_failed(Module, Class, Reason, Stack, Fmt)
	end
.

%% The handler runs in a worker process linked to the connection, so one
%% that hangs can be stopped after handler_timeout (504), and closing the
%% connection takes its worker with it.
call_handler(Module, Req, Fmt, Timeout, Check)
->
	Ref = make_ref(),
	Worker = spawn_link(?MODULE, handler_worker, [self(), Ref, Module, Req, Check]),
	receive
		{Ref, {ok, Response}} -> Response;
		{Ref, {failed, Class, Reason, Stack}} -> handler_failed(Module, Class, Reason, Stack, Fmt)
	after Timeout
		->
			%% Unlinked first, so killing the worker doesn't kill the connection.
			unlink(Worker),
			exit(Worker, kill),
			receive
				{Ref, _Late} -> ok
			after 0 -> ok
			end,
			logger:warning("twbs: ~p:handle/1 took longer than ~B ms, answered 504", [Module, Timeout], ?LOG),
			twbs_events:execute([twbs, handler, timeout], #{timeout => Timeout}, #{module => Module}),
			twbs_http:error_page(504, Fmt)
	end
.

-doc """
With Check (the validate_responses option) the handler's answer is
compared with its description here, in the worker, so the time it takes
counts towards handler_timeout.
""".
-spec handler_worker(pid(), reference(), module(), twbs:request(), boolean()) -> term().
handler_worker(Connection, Ref, Module, Req, Check)
->
	Result = try check_response(Module:handle(Req)) of
		Response -> {ok, Response}
	catch
		Class:Reason:Stack -> {failed, Class, Reason, Stack}
	end,
	case {Check, Result} of
		{true, {ok, Checked}} -> validate_response(Module, Req, Checked);
		_ -> ok
	end,
	Connection ! {Ref, Result}
.

%% Only logs: the answer goes to the client either way.
validate_response(Module, Req = #{method := Method, path := Path}, Response = {Status, _, _})
->
	case response_problems(Module, Req, Response) of
		ok -> ok;
		{mismatch, Problems}
		->
			Format = "twbs: ~p answered ~s ~ts with ~B, which its OpenAPI description doesn't allow: ~p",
			logger:warning(Format, [Module, Method, Path, Status, Problems], ?LOG);
		{failed, Class, Reason}
		->
			logger:error("twbs: checking the answer of ~p failed: ~p:~p", [Module, Class, Reason], ?LOG)
	end
.

response_problems(Module, Req, Response)
->
	case erlang:function_exported(Module, openapi, 0) of
		true
		->
			try
				twbs_validate:response(Module, Req, Response)
			catch
				Class:Reason -> {failed, Class, Reason}
			end;
		false -> ok
	end
.

handler_failed(Module, Class, Reason, Stack, Fmt)
->
	logger:error("twbs: request to ~p failed: ~p:~p ~p", [Module, Class, Reason, Stack], ?LOG),
	Meta = #{module => Module, kind => Class, reason => Reason, stacktrace => Stack},
	twbs_events:execute([twbs, handler, exception], #{}, Meta),
	twbs_http:error_page(500, Fmt)
.

validate_request(true, Module, Req)
->
	case erlang:function_exported(Module, openapi, 0) of
		true -> twbs_validate:request(Module, Req);
		false -> {ok, #{}}
	end
;
validate_request(false, _Module, _Req) -> {ok, #{}}.

check_response(Response)
->
	Checked = {_, Headers, _} = check_shape(Response),
	ok = check_headers(Headers),
	Checked
.

check_shape(Response = {101, Headers, {websocket, Module, _Arg, Opts}})
	when is_list(Headers), is_atom(Module), is_map(Opts)
->
	Response
;
check_shape(Response = {Status, Headers, {stream, Producer}})
	when is_integer(Status), Status >= 200, Status =< 599, is_list(Headers), is_function(Producer, 1)
->
	Response
;
check_shape({Status, Headers, Body}) when is_integer(Status), Status >= 200, Status =< 599, is_list(Headers)
->
	{Status, Headers, iolist_to_binary(Body)}
;
check_shape(Other) -> error({bad_response, Other}).

%% A header's name must be an HTTP token, and its value must not hold CR,
%% LF or NUL: a handler that put user input into a header (a redirect
%% target, a file name) would otherwise let the user add headers, or a
%% whole response, of their own (response splitting).
check_headers([]) -> ok;
check_headers([{Name, Value} | Headers])
->
	case header_name(iolist_to_binary(Name)) andalso header_value(iolist_to_binary(Value)) of
		true -> check_headers(Headers);
		false -> error({bad_header, Name})
	end
;
check_headers([Other | _]) -> error({bad_header, Other}).

header_name(<<>>) -> false;
header_name(Name) -> lists:all(fun token_char/1, binary_to_list(Name)).

token_char(Char) when Char =< 32; Char >= 127 -> false;
token_char(Char) -> not lists:member(Char, "()<>@,;:\\\"/[]?={}").

header_value(Value) -> binary:match(Value, [<<"\r">>, <<"\n">>, <<0>>]) =:= nomatch.

-doc """
"/users/:id/posts" -> [<<"users">>, {param, <<"id">>}, <<"posts">>]; the
same for routes and auth prefixes.
""".
route_key(Prefix)
->
	Segments = binary:split(unicode:characters_to_binary(Prefix), <<"/">>, [global]),
	[key_segment(Segment) || Segment <- Segments, Segment =/= <<>>]
.

key_segment(<<":", Name/binary>>) when Name =/= <<>> -> {param, Name};
key_segment(Segment) -> Segment.

-doc """
Back to text: "/users/:id/posts", or "/users/{id}/posts" for OpenAPI.
""".
route_path(Key) -> iolist_to_binary(["/" | lists:join("/", [path_segment(Segment) || Segment <- Key])]).

openapi_path(Key) -> iolist_to_binary(["/" | lists:join("/", [template_segment(Segment) || Segment <- Key])]).

path_segment({param, Name}) -> <<":", Name/binary>>;
path_segment(Segment) -> Segment.

template_segment({param, Name}) -> <<"{", Name/binary, "}">>;
template_segment(Segment) -> Segment.
