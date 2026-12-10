-module(twbs_test_handler).

%% A handler for the tests: echoes what twbs handed it, crashes on /crash,
%% returns nonsense on /bad, and has a richer OpenAPI description than
%% users_api to exercise the validator.

-export([handle/1, openapi/0]).

-define(KEY_PATTERN, <<"^key-[0-9]+$">>).
-define(JSON, [{"Content-Type", "application/json"}]).

handle(#{path_info := [<<"crash">>]}) -> error(boom);
handle(#{path_info := [<<"csp">>]}) -> {200, [{"content-security-policy", "img-src *"}], <<"ok">>};
handle(#{path_info := [<<"shared">>]}) -> {200, [{"cross-origin-resource-policy", "cross-origin"}], <<"ok">>};
handle(#{path_info := [<<"camera">>]}) -> {200, [{"permissions-policy", "camera=(self)"}], <<"ok">>};
%% Headers that are twbs's to send, and a 205 with a body it mustn't have.
handle(#{path_info := [<<"framing">>]})
->
	Own = [
		{"Content-Length", "99"},
		{"Transfer-Encoding", "chunked"},
		{"Connection", "close"},
		{"Date", "Thu, 01 Jan 2026 00:00:00 GMT"}],
	{200, Own, <<"hello">>}
;
handle(#{path_info := [<<"reset">>]}) -> {205, [], <<"not sent">>};
handle(#{path_info := [<<"headers">>], headers := Headers}) -> {200, ?JSON, json:encode(maps:from_list(Headers))};
handle(#{path_info := [<<"frame">>]}) -> {200, [{"X-Frame-Options", "SAMEORIGIN"}], <<"ok">>};
handle(#{path_info := [<<"slow">>]})
->
	timer:sleep(1000),
	{200, [], <<"slow">>}
;
handle(#{path_info := [<<"hang">>]})
->
	timer:sleep(infinity),
	{200, [], <<"never">>}
;
handle(#{path_info := [<<"bad">>]}) -> not_a_response;
handle(#{path_info := [<<"big">>]}) -> {200, [{"Content-Type", "text/plain"}, {"ETag", "\"v1\""}], big()};
handle(#{path_info := [<<"stream">>]}) -> {200, [{"Content-Type", "text/plain"}], {stream, fun stream/1}};
handle(#{path_info := [<<"stream_crash">>]}) -> {200, [{"Content-Type", "text/plain"}], {stream, fun stream_crash/1}};
handle(#{path_info := [<<"events">>]}) -> twbs:sse(fun events/1);
handle(#{path_info := [<<"wait">>]}) -> twbs:sse(fun wait/1);
handle(#{path_info := [<<"poll">>]}) -> twbs:sse(fun poll/1);
handle(#{path_info := [<<"quiet">>]}) -> twbs:sse(fun quiet/1, #{heartbeat => 100});
handle(#{path_info := [<<"quiet_off">>]}) -> twbs:sse(fun quiet/1, #{heartbeat => false});
handle(Req = #{path_info := [<<"ws">>]}) -> twbs_ws:upgrade(Req, twbs_test_ws, none, #{max_frame => 1000});
handle(Req = #{path_info := [<<"ws_origin">>]})
->
	twbs_ws:upgrade(Req, twbs_test_ws, none, #{origins => ["https://ok.test"]})
;
handle(#{path_info := [<<"answers">>, <<"good">>]}) -> {200, ?JSON, <<"{\"ok\":true}">>};
handle(#{path_info := [<<"answers">>, <<"bad">>]}) -> {200, ?JSON, <<"{\"ok\":\"yes\"}">>};
handle(#{path_info := [<<"answers">>, <<"down">>]}) -> {503, ?JSON, <<"{}">>};
%% Sessions: GET shows it (and the CSRF token, when there is one), POST
%% sets it to the JSON body, DELETE clears it.
handle(Req = #{method := 'GET', path_info := [<<"session">>]})
->
	Out = #{session => twbs_session:get(Req), csrf => maps:get(csrf_token, Req, null)},
	{200, ?JSON, json:encode(Out)}
;
handle(Req = #{method := 'POST', path_info := [<<"session">>], body := Body})
->
	case decode(Body) of
		{ok, Data} when is_map(Data) -> twbs_session:put(Req, Data, {200, ?JSON, <<"{}">>});
		_ -> {400, ?JSON, <<"{}">>}
	end
;
handle(Req = #{method := 'DELETE', path_info := [<<"session">>]}) -> twbs_session:clear(Req, {204, [], <<>>});
%% Form values are the client's bytes, not always UTF-8: text/1 them for JSON.
handle(Req = #{path_info := [<<"forms">>]})
->
	Form = maps:from_list([{text(Name), safe(Value)} || {Name, Value} <- maps:to_list(maps:get(form, Req, #{}))]),
	Out = #{form => Form, parts => length(maps:get(parts, Req, []))},
	{200, ?JSON, json:encode(Out)}
;
handle(Req = #{path_info := [<<"upload">>]})
->
	Parts = case twbs_multipart:parse(Req) of
		{ok, Found} -> [part_summary(Part) || Part <- Found];
		{error, Reason} -> atom_to_binary(Reason)
	end,
	Out = #{
		body_size => byte_size(maps:get(body, Req)),
		body_file => file_size(maps:get(body_file, Req, none)),
		body_dir => file_dir(maps:get(body_file, Req, none)),
		parts => Parts},
	{200, [{"Content-Type", "application/json"}], json:encode(Out)}
;
handle(Req)
->
	Out = #{
		route => maps:get(path_info, Req),
		params => maps:get(params, Req, none),
		json => maps:get(json, Req, none),
		client => list_to_binary(inet:ntoa(maps:get(client, Req))),
		bindings => maps:get(bindings, Req, #{}),
		scheme => maps:get(scheme, Req)},
	{200, [{"Content-Type", "application/json"}], json:encode(Out)}
.

big() -> binary:copy(<<"twbs compresses text. ">>, 200).

%% What the upload tests check: name, filename, and the body's size and
%% first bytes, read back from its file when it has one.
part_summary(Part = #{name := Name, content_type := Type, body := Body})
->
	Data = case Body of
		{file, Path, _Size}
		->
			{ok, Read} = file:read_file(Path),
			Read;
		Binary -> Binary
	end,
	#{
		name => text(Name),
		filename => text(maps:get(filename, Part, null)),
		type => text(Type),
		in_file => is_tuple(Body),
		size => byte_size(Data),
		head => text(binary:part(Data, 0, min(8, byte_size(Data))))}
.

%% Parts hold whatever bytes the client sent; JSON needs UTF-8.
text(null) -> null;
text(Bytes)
->
	case unicode:characters_to_binary(Bytes) of
		Text when is_binary(Text) -> Text;
		_ -> unicode:characters_to_binary(Bytes, latin1)
	end
.

file_size(none) -> null;
file_size(File) -> filelib:file_size(File).

safe(Value) when is_binary(Value) -> text(Value);
safe(Values) when is_list(Values) -> [safe(Value) || Value <- Values];
safe(Value) -> Value.

decode(Body)
->
	try
		{ok, json:decode(Body)}
	catch
		_:_ -> error
	end
.

file_dir(none) -> null;
file_dir(File) -> unicode:characters_to_binary(filename:dirname(File)).

%% Long-lived streams that end when the server stops: one waits for the
%% message, the other asks twbs:stopping/0 now and then.
wait(Stream)
->
	ok = twbs:send_event(Stream, <<"waiting">>),
	receive
		{twbs, stopping} -> twbs:send_event(Stream, <<"bye">>)
	after 10000 -> twbs:send_event(Stream, <<"too late">>)
	end
.

%% Sends one event, then nothing: twbs's comment lines keep it going, and
%% tell it when the client has gone. Says how it ended to the test's
%% twbs_test_sse_watcher, if one is registered.
quiet(Stream)
->
	ok = twbs:send_event(Stream, <<"started">>),
	Ended = receive
		{twbs, stopping} -> stopping
	after 5000 -> timeout
	end,
	case whereis(twbs_test_sse_watcher) of
		undefined -> ok;
		Watcher -> Watcher ! {sse_ended, Ended}
	end
.

poll(Stream)
->
	ok = twbs:send_event(Stream, <<"polling">>),
	poll_until_stopping(Stream, 200)
.

poll_until_stopping(Stream, 0) -> twbs:send_event(Stream, <<"too late">>);
poll_until_stopping(Stream, Left)
->
	case twbs:stopping() of
		true -> twbs:send_event(Stream, <<"bye">>);
		false
		->
			timer:sleep(50),
			poll_until_stopping(Stream, Left - 1)
	end
.

stream(Stream)
->
	ok = twbs:send_chunk(Stream, <<"one ">>),
	ok = twbs:send_chunk(Stream, <<>>),
	ok = twbs:send_chunk(Stream, [<<"two ">>, "three"])
.

stream_crash(Stream)
->
	ok = twbs:send_chunk(Stream, <<"partial">>),
	error(stream_boom)
.

events(Stream)
->
	ok = twbs:send_event(Stream, #{comment => "hello"}),
	ok = twbs:send_event(Stream, <<"plain">>),
	ok = twbs:send_event(Stream, #{id => "7", event => "update\nx", retry => 500, data => <<"a\nb">>})
.

openapi()
->
	#{
		paths => #{
			<<"/items">> => #{get => list_items(), post => create_item()},
			<<"/items/{id}">> => #{get => get_item()},
			<<"/items/me">> => #{get => #{responses => #{200 => #{description => <<"ok">>}}}},
			<<"/forms">> => #{post => form_upload()},
			<<"/answers/{which}">> => #{get => answers()}},
		components => #{schemas => #{'Item' => item(), 'Owner' => owner()}}}
.

list_items()
->
	#{
		parameters => [
			#{name => limit, in => query, schema => #{type => integer, minimum => 1, maximum => 100}},
			#{name => active, in => query, schema => #{type => boolean}},
			#{name => tag, in => query, schema => #{type => array, items => #{type => string, enum => [red, green]}}},
			#{name => 'X-Api-Key', in => header, required => true, schema => api_key()}],
		responses => #{200 => #{description => <<"ok">>}}}
.

%% A form with a short title, a count, tags from a list, and a file.
form_upload()
->
	Fields = #{
		type => object,
		required => [title, file],
		additionalProperties => false,
		properties => #{
			title => #{type => string, maxLength => 10},
			count => #{type => integer, minimum => 1},
			tags => #{type => array, items => #{type => string, enum => [a, b]}},
			file => #{type => string, format => binary}}},
	Content = #{'multipart/form-data' => #{schema => Fields}},
	#{requestBody => #{required => true, content => Content}, responses => #{200 => #{description => <<"ok">>}}}
.

create_item()
->
	Content = #{
		'application/json' => #{schema => #{'$ref' => <<"#/components/schemas/Item">>}},
		'text/plain' => #{schema => #{type => string}}},
	#{requestBody => #{required => true, content => Content}, responses => #{200 => #{description => <<"ok">>}}}
.

get_item()
->
	#{
		parameters => [#{name => id, in => path, required => true, schema => positive()}],
		responses => #{200 => #{description => <<"ok">>}}}
.

item()
->
	#{
		type => object,
		required => [name, size],
		additionalProperties => #{type => string},
		properties => #{
			name => #{type => string, minLength => 2, maxLength => 5},
			size => #{type => number, multipleOf => 0.5},
			tags => #{type => array, items => #{type => string}, uniqueItems => true, maxItems => 3},
			point => #{type => array, prefixItems => [#{type => integer}, #{type => integer}], items => false},
			kind => #{oneOf => [#{const => a}, #{const => b}]},
			code => #{anyOf => [#{type => integer}, #{type => string, pattern => <<"^[A-Z]+$">>}]},
			note => #{'not' => #{type => <<"null">>}},
			owner => #{'$ref' => <<"#/components/schemas/Owner">>}}}
.

owner() -> #{type => object, required => [id], properties => #{id => #{type => integer}}}.

positive() -> #{type => integer, exclusiveMinimum => 0}.

%% For response validation: 200 with a JSON object whose ok is a boolean,
%% or any 4XX.
answers()
->
	Ok = #{type => object, required => [ok], properties => #{ok => #{type => boolean}}},
	#{
		responses => #{
			200 => #{description => <<"ok">>, content => #{'application/json' => #{schema => Ok}}},
			'4XX' => #{description => <<"a client error">>}}}
.

api_key() -> #{type => string, pattern => ?KEY_PATTERN}.
