-module(twbs_validate).

-moduledoc """
Checks a request against its handler's OpenAPI description before twbs
calls the handler. twbs uses it when the validate option is on (the
default) and the handler exports `openapi/0`.

## What is checked

- path, query and header parameters: required ones must be there, and
  each value must match its schema after the text is turned into the
  schema's type ("42" -> 42 for an integer, "true" -> true, ...)
- the request body: there if required, a Content-Type the operation
  lists, and for JSON media types the decoded body against its schema
- multipart/form-data bodies, in memory or in a body_file: the fields
  as an object against the schema. Text fields are turned into the
  type their property wants, as parameters are; a field sent more
  than once is an array when its property is one; a file counts as its
  filename (so `{type: string, format: binary}` fits it)

Requests for paths or methods the description doesn't list are passed
through unchecked, so the handler can still answer them (404, 405,
OPTIONS, ...). Cookie parameters are not checked.

A request that passes reaches the handler with extra keys:

```text
params => #{<<"id">> => 42, ...}   the checked parameters, converted
json   => #{<<"name">> => ...}     the decoded body, for JSON bodies
form   => #{<<"title">> => ...}    the fields, for form data
parts  => [Part]                   the parts, as twbs_multipart:parse/1
                                   gives them, for form data
```

One that fails gets 400 (parameters, missing body, broken JSON or form
data), 415 (Content-Type) or 422 (body doesn't match its schema), with a JSON list
of every problem found:

```json
{"error": "...", "details": [{"in": "body", "field": "/name", "message": "must be string"}]}
```

`response/3` checks a handler's answer the same way, for the
validate_responses option: the status must be one the operation lists
(exactly, as 2XX, or as default), and a JSON body must match that
response's schema. twbs only logs what it finds.

JSON Schema keywords checked: $ref (inside the document), type, enum,
const, properties, required, additionalProperties, minProperties,
maxProperties, items, prefixItems, minItems, maxItems, uniqueItems,
minLength, maxLength, pattern, minimum, maximum, exclusiveMinimum,
exclusiveMaximum, multipleOf, allOf, anyOf, oneOf, not, and format for
email, date-time, date, uuid, ipv4 and ipv6 (other formats are treated as
notes, as JSON Schema allows). patternProperties is ignored.
""".

-export([request/2, response/3, schema/3]).

-define(MAX_DIGITS, 1000).           % in an integer of a JSON body, sign included
-define(MAX_DIGITS_TEXT, "1000").
-define(MAX_PROBLEMS, 50).           % listed in one answer; checking stops about there
-define(MAX_PROBLEMS_TEXT, "50").
-define(UUID,<<"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$">>).

%% ---------------------------------------------------------------------
%% Requests
%% ---------------------------------------------------------------------

%% {ok, Extra} to call the handler with Extra merged into the request, or
%% {reject, Response} to answer with Response instead.
-type extra() :: #{params => map(), json => term(), form => map(), parts => [twbs_multipart:part()]}.

-doc """
Checks Req against Module's description: {ok, Extra} with the keys to
add to the request (params, json, form, parts), or {reject, Response}
with the 400, 415 or 422 to send instead.
""".
-spec request(module(), twbs:request()) -> {ok, extra()} | {reject, twbs:response()}.
request(Module, Req = #{method := Method, path_info := PathInfo})
->
	Doc = spec(Module),
	case find_operation(Doc, method_name(Method), PathInfo) of
		none -> {ok, #{}};
		{ok, Operation, Parameters, PathParams}
		->
			case check_parameters(Parameters, PathParams, Req, Doc) of
				{ok, Params}
				->
					case check_body(Operation, Req, Doc) of
						{ok, Extra} -> {ok, Extra#{params => Params}};
						{error, Status, Details} -> {reject, rejection(Status, Details)}
					end;
				{error, Status, Details} -> {reject, rejection(Status, Details)}
			end
	end
.

-doc """
ok, or {mismatch, Problems} when the answer isn't one the description
allows. Streams and WebSockets are not checked.
""".
-spec response(module(), twbs:request(), twbs:response()) -> ok | {mismatch, [map()]}.
response(Module, #{method := Method, path_info := PathInfo}, {Status, Headers, Body})
->
	Doc = spec(Module),
	case find_operation(Doc, method_name(Method), PathInfo) of
		none -> ok;
		{ok, Operation, _Parameters, _PathParams}
		->
			case response_for(Status, maps:get(<<"responses">>, Operation, #{})) of
				none -> {mismatch, [#{in => status, message => <<"is not one of the operation's responses">>}]};
				{ok, Response} when is_binary(Body) -> check_answer(resolve(Response, Doc), Headers, Body, Doc);
				{ok, _Response} -> ok
			end
	end
.

%% "200", then "2XX", then "default".
response_for(Status, Responses)
->
	Class = <<(integer_to_binary(Status div 100))/binary, "XX">>,
	Keys = [{string:uppercase(Key), Value} || {Key, Value} <- maps:to_list(Responses)],
	Wanted = [integer_to_binary(Status), Class, <<"DEFAULT">>],
	case [Value || Key <- Wanted, {Declared, Value} <- Keys, Declared =:= Key] of
		[Response | _] -> {ok, Response};
		[] -> none
	end
.

check_answer(_Response, _Headers, <<>>, _Doc) -> ok;
check_answer(Response, Headers, Body, Doc)
->
	Content = maps:get(<<"content">>, Response, #{}),
	Type = media_type([{header_name(Name), iolist_to_binary(Value)} || {Name, Value} <- Headers]),
	case {map_size(Content), find_media(Type, Content)} of
		{0, _} -> ok;
		{_, none}
		->
			{mismatch, [#{in => header, name => <<"content-type">>, message => <<"is not one the response lists">>}]};
		{_, {ok, Media}}
		->
			case is_json(Type) of
				true -> check_answer_json(Body, maps:get(<<"schema">>, Media, true), Doc);
				false -> ok
			end
	end
.

header_name(Name) -> twbs_text:lower(Name).

check_answer_json(Body, Schema, Doc)
->
	try json:decode(Body) of
		Json
		->
			case schema(Schema, Json, Doc) of
				[] -> ok;
				Problems -> {mismatch, details(#{in => body}, Problems)}
			end
	catch
		error:_ -> {mismatch, [#{in => body, message => <<"is not valid JSON">>}]}
	end
.

rejection(Status, Details)
->
	Printable = [maps:map(fun printable/2, Detail) || Detail <- Details],
	Body = json:encode(#{error => message(Status), details => Printable}),
	{Status, [{"Content-Type", "application/json"}], iolist_to_binary(Body)}
.

%% A field name from form data is whatever bytes the client sent, and
%% JSON can only carry UTF-8: bytes that aren't are shown as Latin-1.
printable(_Key, Value) when is_binary(Value)
->
	case unicode:characters_to_binary(Value) of
		Text when is_binary(Text) -> Text;
		_ -> unicode:characters_to_binary(Value, latin1)
	end
;
printable(_Key, Value) -> Value.

message(400) -> <<"the request does not match the API description">>;
message(415) -> <<"unsupported Content-Type">>;
message(422) -> <<"the request body does not match its schema">>.

%% The handler's description as plain JSON terms (binary keys and text),
%% so atoms and binaries in openapi/0 look the same. Cached until the
%% module is reloaded.
spec(Module)
->
	Key = {?MODULE, Module},
	Md5 = Module:module_info(md5),
	case persistent_term:get(Key, undefined) of
		{Md5, Spec} -> Spec;
		_
		->
			Spec = json:decode(iolist_to_binary(json:encode(Module:openapi()))),
			persistent_term:put(Key, {Md5, Spec}),
			Spec
	end
.

method_name(Method) when is_atom(Method) -> string:lowercase(atom_to_binary(Method));
method_name(Method) -> twbs_text:lower(Method).

%% ---------------------------------------------------------------------
%% Finding the operation: the path template that matches path_info, with
%% the most literal segments winning ("/me" beats "/{id}").
%% ---------------------------------------------------------------------

find_operation(Doc, Method, PathInfo)
->
	Templates = maps:to_list(maps:get(<<"paths">>, Doc, #{})),
	case lists:reverse(lists:keysort(1, path_matches(Templates, PathInfo))) of
		[{_, Item0, PathParams} | _]
		->
			Item = resolve(Item0, Doc),
			case maps:find(Method, Item) of
				{ok, Operation0}
				->
					Operation = resolve(Operation0, Doc),
					{ok, Operation, parameters(Item, Operation, Doc), PathParams};
				error -> none
			end;
		[] -> none
	end
.

%% [{LiteralCount, PathItem, PathParams}] for every template that matches.
path_matches([], _PathInfo) -> [];
path_matches([{Template, Item} | Rest], PathInfo)
->
	case match_path(segments(Template), PathInfo, #{}) of
		{ok, PathParams} -> [{literal_count(Template), Item, PathParams} | path_matches(Rest, PathInfo)];
		nomatch -> path_matches(Rest, PathInfo)
	end
.

segments(Template) -> [Seg || Seg <- binary:split(Template, <<"/">>, [global]), Seg =/= <<>>].

literal_count(Template) -> length([Seg || Seg <- segments(Template), not is_param(Seg)]).

is_param(Seg = <<"{", _/binary>>) -> binary:last(Seg) =:= $};
is_param(_Seg) -> false.

match_path([], [], Params) -> {ok, Params};
match_path([Template | Templates], [Seg | Segs], Params)
->
	case is_param(Template) of
		true
		->
			Name = binary:part(Template, 1, byte_size(Template) - 2),
			match_path(Templates, Segs, Params#{Name => Seg});
		false when Template =:= Seg -> match_path(Templates, Segs, Params);
		false -> nomatch
	end
;
match_path(_Templates, _Segs, _Params) -> nomatch.

%% Path-level parameters, unless the operation redefines one with the same
%% name and location.
parameters(Item, Operation, Doc)
->
	ItemParams = [resolve(Param, Doc) || Param <- maps:get(<<"parameters">>, Item, [])],
	OperationParams = [resolve(Param, Doc) || Param <- maps:get(<<"parameters">>, Operation, [])],
	Redefined = [param_key(Param) || Param <- OperationParams],
	[Param || Param <- ItemParams, not lists:member(param_key(Param), Redefined)] ++ OperationParams
.

param_key(Param) -> {maps:get(<<"name">>, Param, undefined), maps:get(<<"in">>, Param, undefined)}.

%% ---------------------------------------------------------------------
%% Parameters
%% ---------------------------------------------------------------------

check_parameters(Parameters, PathParams, Req, Doc)
->
	Results = [check_parameter(Param, PathParams, Req, Doc) || Param <- Parameters],
	case [Problem || {error, Problems} <- Results, Problem <- Problems] of
		[] -> {ok, maps:from_list([{Name, Value} || {ok, Name, Value} <- Results])};
		Problems -> {error, 400, Problems}
	end
.

check_parameter(Param = #{<<"name">> := Name, <<"in">> := In}, PathParams, Req, Doc)
->
	Schema = maps:get(<<"schema">>, Param, true),
	Required = In =:= <<"path">> orelse maps:get(<<"required">>, Param, false) =:= true,
	case raw_values(In, Name, PathParams, Req) of
		skip -> absent;
		[] when Required -> {error, [#{in => In, name => Name, message => <<"is required">>}]};
		[] -> absent;
		Raw
		->
			Value = coerce_parameter(In, Raw, resolve(Schema, Doc)),
			case schema(Schema, Value, Doc) of
				[] -> {ok, Name, Value};
				Problems -> {error, details(#{in => In, name => Name}, Problems)}
			end
	end
;
check_parameter(_Param, _PathParams, _Req, _Doc) -> absent.

raw_values(<<"path">>, Name, PathParams, _Req)
->
	case maps:find(Name, PathParams) of
		{ok, Value} -> [Value];
		error -> []
	end
;
raw_values(<<"query">>, Name, _PathParams, #{query := Query})
->
	[query_value(Value) || {Key, Value} <- Query, Key =:= Name]
;
raw_values(<<"header">>, Name, _PathParams, #{headers := Headers})
->
	Lower = string:lowercase(Name),
	[Value || {Key, Value} <- Headers, Key =:= Lower]
;
raw_values(_In, _Name, _PathParams, _Req) -> skip.

%% "?flag" with no "=" arrives as true.
query_value(true) -> <<>>;
query_value(Value) -> Value.

%% Arrays come as repeated query keys (?tag=a&tag=b) or, in paths and
%% headers, as one comma-separated value.
coerce_parameter(In, Raw, Schema)
->
	case lists:member(<<"array">>, types(Schema)) of
		true
		->
			Items = maps:get(<<"items">>, Schema, true),
			Values = case In of
				<<"query">> -> Raw;
				_ -> binary:split(hd(Raw), <<",">>, [global])
			end,
			[coerce(Value, Items) || Value <- Values];
		false -> coerce(hd(Raw), Schema)
	end
.

%% The first of the schema's types the text can be read as; otherwise the
%% text itself, which the schema check then reports.
coerce(Text, Schema) when is_map(Schema)
->
	case [Value || Type <- types(Schema), {ok, Value} <- [parse(Type, Text)]] of
		[Value | _] -> Value;
		[] -> Text
	end
;
coerce(Text, _Schema) -> Text.

parse(<<"integer">>, Text) -> parse_integer(Text);
parse(<<"number">>, Text)
->
	case parse_integer(Text) of
		{ok, Value} -> {ok, Value};
		error -> parse_float(Text)
	end
;
parse(<<"boolean">>, <<"true">>) -> {ok, true};
parse(<<"boolean">>, <<"false">>) -> {ok, false};
parse(<<"string">>, Text) -> {ok, Text};
parse(_Type, _Text) -> error.

%% Too long to be worth the CPU (see decode_json/1): it stays text, which
%% the schema then reports.
parse_integer(Text) when byte_size(Text) > ?MAX_DIGITS -> error;
parse_integer(Text)
->
	try binary_to_integer(Text) of
		Value -> {ok, Value}
	catch
		error:badarg -> error
	end
.

parse_float(Text)
->
	try binary_to_float(Text) of
		Value -> {ok, Value}
	catch
		error:badarg -> error
	end
.

%% ---------------------------------------------------------------------
%% Request body
%% ---------------------------------------------------------------------

check_body(Operation, Req = #{headers := Headers, body := Body}, Doc)
->
	case maps:find(<<"requestBody">>, Operation) of
		error -> {ok, #{}};
		{ok, RequestBody0}
		->
			RequestBody = resolve(RequestBody0, Doc),
			Content = maps:get(<<"content">>, RequestBody, #{}),
			Required = maps:get(<<"required">>, RequestBody, false) =:= true,
			case {Body, maps:is_key(body_file, Req)} of
				{<<>>, false} when Required -> {error, 400, [#{in => body, message => <<"is required">>}]};
				{<<>>, false} -> {ok, #{}};
				_ -> check_media(media_type(Headers), Content, Req, Doc)
			end
	end
.

check_media(Type, Content, Req, Doc)
->
	case find_media(Type, Content) of
		none
		->
			Allowed = lists:join(<<", ">>, lists:sort(maps:keys(Content))),
			Message = iolist_to_binary(["must be one of: ", Allowed]),
			{error, 415, [#{in => header, name => <<"content-type">>, message => Message}]};
		{ok, Media}
		->
			Schema = maps:get(<<"schema">>, Media, true),
			case body_kind(Type, Req) of
				json -> check_json(maps:get(body, Req), Schema, Doc);
				form -> check_form(Req, Schema, Doc);
				other -> {ok, #{}}
			end
	end
.

%% JSON is only checked in memory: an upload in a body_file has its media
%% type checked, not its content. Form data is read from either.
body_kind(<<"multipart/form-data">>, _Req) -> form;
body_kind(_Type, #{body_file := _}) -> other;
body_kind(Type, _Req)
->
	case is_json(Type) of
		true -> json;
		false -> other
	end
.

check_form(Req, Schema, Doc)
->
	case twbs_multipart:parse(Req) of
		{ok, Parts}
		->
			Form = form_object(Parts, resolve(Schema, Doc), Doc),
			case schema(Schema, Form, Doc) of
				[] -> {ok, #{form => Form, parts => Parts}};
				Problems -> {error, 422, details(#{in => body}, Problems)}
			end;
		{error, _} -> {error, 400, [#{in => body, message => <<"is not valid multipart/form-data">>}]}
	end
.

form_object(Parts, Schema, Doc)
->
	Properties = properties(Schema),
	Names = lists:usort([Name || #{name := Name} <- Parts]),
	maps:from_list([{Name, form_field(Name, Parts, maps:get(Name, Properties, true), Doc)} || Name <- Names])
.

properties(#{<<"properties">> := Properties}) when is_map(Properties) -> Properties;
properties(_Schema) -> #{}.

form_field(Name, Parts, Property0, Doc)
->
	Property = resolve(Property0, Doc),
	Values = [part_value(Part) || Part = #{name := PartName} <- Parts, PartName =:= Name],
	case lists:member(<<"array">>, types(Property)) of
		true
		->
			Items = resolve(maps:get(<<"items">>, Property, true), Doc),
			[coerce(Value, Items) || Value <- Values];
		false -> coerce(hd(Values), Property)
	end
.

part_value(#{filename := FileName}) -> FileName;
part_value(#{body := Body}) -> Body.

check_json(Body, Schema, Doc)
->
	case decode_json(Body) of
		{ok, Json}
		->
			case schema(Schema, Json, Doc) of
				[] -> {ok, #{json => Json}};
				Problems -> {error, 422, details(#{in => body}, Problems)}
			end;
		{error, Message} -> {error, 400, [#{in => body, message => Message}]}
	end
.

%% json:decode/1, but refusing integers of more than ?MAX_DIGITS digits:
%% making an integer of a million digits takes a second of CPU, which a
%% client could ask for over and over. A float that long is refused as
%% quickly as any other bad number.
decode_json(Body)
->
	try json:decode(Body, ok, #{integer => fun json_integer/1}) of
		{Json, ok, <<>>} -> {ok, Json};
		{_Json, ok, _Rest} -> {error, <<"is not valid JSON">>}
	catch
		error:number_too_long -> {error, <<"has a number longer than ", ?MAX_DIGITS_TEXT, " digits">>};
		error:_ -> {error, <<"is not valid JSON">>}
	end
.

json_integer(Digits) when byte_size(Digits) > ?MAX_DIGITS -> error(number_too_long);
json_integer(Digits) -> binary_to_integer(Digits).

%% "Application/JSON; charset=utf-8" -> <<"application/json">>
media_type(Headers)
->
	case lists:keyfind(<<"content-type">>, 1, Headers) of
		{_, Value} -> twbs_text:lower(twbs_text:trim(hd(binary:split(Value, <<";">>))));
		false -> <<>>
	end
.

%% An exact match first, then "type/*", then "*/*".
find_media(Type, Content)
->
	Declared = [{string:lowercase(Key), Media} || {Key, Media} <- maps:to_list(Content)],
	[Major | _] = binary:split(Type, <<"/">>),
	Candidates = [Type, <<Major/binary, "/*">>, <<"*/*">>],
	case [Media || Candidate <- Candidates, {Key, Media} <- Declared, Key =:= Candidate] of
		[Media | _] -> {ok, Media};
		[] -> none
	end
.

is_json(<<"application/json">>) -> true;
is_json(Type) -> binary:longest_common_suffix([Type, <<"+json">>]) =:= 5.

%% One detail per problem, but no more than ?MAX_PROBLEMS: a body of a
%% million bad items would otherwise get an answer many times its size.
%% The last detail then says the list was cut.
details(Base, Problems) when length(Problems) >= ?MAX_PROBLEMS
->
	Listed = [detail(Base, Problem) || Problem <- lists:sublist(Problems, ?MAX_PROBLEMS)],
	Listed ++ [Base#{message => <<"only the first ", ?MAX_PROBLEMS_TEXT, " problems are listed">>}]
;
details(Base, Problems) -> [detail(Base, Problem) || Problem <- Problems].

detail(Base, {<<>>, Message}) -> Base#{message => Message};
detail(Base, {Field, Message}) -> Base#{field => Field, message => Message}.

%% ---------------------------------------------------------------------
%% JSON Schema
%% ---------------------------------------------------------------------

-doc """
[{Field, Message}] for every problem; [] when Value matches. Field is a
JSON pointer into Value: <<>> for Value itself, <<"/name">>, <<"/tags/2">>.
An array's items and an object's fields are checked only until there are
50 problems, so a long list may be cut short.
""".
-spec schema(term(), term(), map()) -> [{binary(), binary()}].
schema(Schema, Value, Doc) -> [{pointer(Path), Message} || {Path, Message} <- check(Value, Schema, [], Doc)].

check(_Value, true, _Path, _Doc) -> [];
check(_Value, false, Path, _Doc) -> [{Path, <<"is not allowed">>}];
check(Value, Schema, Path, Doc) when is_map(Schema)
->
	case maps:take(<<"$ref">>, Schema) of
		{Ref, Rest}
		->
			case lookup(Ref, Doc) of
				{ok, Target} -> check(Value, Target, Path, Doc) ++ check(Value, Rest, Path, Doc);
				error -> [{Path, <<"has a schema that refers to ", Ref/binary, ", which does not exist">>}]
			end;
		error
		->
			case check_type(Value, Schema) of
				ok -> keywords(Value, Schema, Path, Doc);
				{error, Message} -> [{Path, Message}]
			end
	end
;
check(_Value, _Schema, _Path, _Doc) -> [].

keywords(Value, Schema, Path, Doc)
->
	lists:append([
		enum(Value, Schema, Path),
		const(Value, Schema, Path),
		all_of(Value, Schema, Path, Doc),
		any_of(Value, Schema, Path, Doc),
		one_of(Value, Schema, Path, Doc),
		negation(Value, Schema, Path, Doc),
		by_type(Value, Schema, Path, Doc)])
.

by_type(Value, Schema, Path, _Doc) when is_binary(Value) -> string_checks(Value, Schema, Path);
by_type(Value, Schema, Path, _Doc) when is_number(Value) -> number_checks(Value, Schema, Path);
by_type(Value, Schema, Path, Doc) when is_list(Value) -> array_checks(Value, Schema, Path, Doc);
by_type(Value, Schema, Path, Doc) when is_map(Value) -> object_checks(Value, Schema, Path, Doc);
by_type(_Value, _Schema, _Path, _Doc) -> [].

check_type(Value, Schema)
->
	case types(Schema) of
		[] -> ok;
		Types
		->
			case [Type || Type <- Types, is_type(Type, Value)] =/= [] of
				true -> ok;
				false -> {error, iolist_to_binary(["must be ", lists:join(" or ", Types)])}
			end
	end
.

types(#{<<"type">> := Type}) when is_binary(Type) -> [Type];
types(#{<<"type">> := Types}) when is_list(Types) -> Types;
types(_Schema) -> [].

is_type(<<"null">>, Value) -> Value =:= null;
is_type(<<"boolean">>, Value) -> is_boolean(Value);
is_type(<<"integer">>, Value) when is_float(Value) -> Value == trunc(Value);
is_type(<<"integer">>, Value) -> is_integer(Value);
is_type(<<"number">>, Value) -> is_number(Value);
is_type(<<"string">>, Value) -> is_binary(Value);
is_type(<<"array">>, Value) -> is_list(Value);
is_type(<<"object">>, Value) -> is_map(Value);
is_type(_Type, _Value) -> false.

enum(Value, Schema, Path)
->
	case maps:find(<<"enum">>, Schema) of
		{ok, Allowed} when is_list(Allowed)
		->
			case [Option || Option <- Allowed, Option == Value] =/= [] of
				true -> [];
				false
				->
					Options = lists:join(", ", [show(Option) || Option <- Allowed]),
					[{Path, iolist_to_binary(["must be one of: ", Options])}]
			end;
		_ -> []
	end
.

const(Value, Schema, Path)
->
	case maps:find(<<"const">>, Schema) of
		{ok, Const} when Const == Value -> [];
		{ok, Const} -> [{Path, iolist_to_binary(["must be ", show(Const)])}];
		error -> []
	end
.

all_of(Value, Schema, Path, Doc)
->
	[Problem || Sub <- list(<<"allOf">>, Schema), Problem <- check(Value, Sub, Path, Doc)]
.

any_of(Value, Schema, Path, Doc)
->
	case list(<<"anyOf">>, Schema) of
		[] -> [];
		Subs
		->
			case [Sub || Sub <- Subs, check(Value, Sub, Path, Doc) =:= []] =/= [] of
				true -> [];
				false -> [{Path, <<"must match at least one of the allowed schemas">>}]
			end
	end
.

one_of(Value, Schema, Path, Doc)
->
	case list(<<"oneOf">>, Schema) of
		[] -> [];
		Subs
		->
			case length([Sub || Sub <- Subs, check(Value, Sub, Path, Doc) =:= []]) of
				1 -> [];
				_ -> [{Path, <<"must match exactly one of the allowed schemas">>}]
			end
	end
.

negation(Value, Schema, Path, Doc)
->
	case maps:find(<<"not">>, Schema) of
		{ok, Sub}
		->
			case check(Value, Sub, Path, Doc) of
				[] -> [{Path, <<"must not match the excluded schema">>}];
				_ -> []
			end;
		error -> []
	end
.

string_checks(Value, Schema, Path)
->
	Length = text_length(Value),
	lists:append([
		format(Value, Schema, Path),
		limit(Schema, <<"minLength">>, Length, at_least, Path, {"must be at least ", "character", " long"}),
		limit(Schema, <<"maxLength">>, Length, at_most, Path, {"must be at most ", "character", " long"}),
		pattern(Value, Schema, Path)])
.

format(Value, #{<<"format">> := Format}, Path) when is_binary(Format)
->
	case is_format(Format, Value) of
		false -> [{Path, <<"must be a valid ", Format/binary>>}];
		_ -> []
	end
;
format(_Value, _Schema, _Path) -> [].

%% true or false for the formats twbs knows, unknown for the rest.
is_format(<<"email">>, Value) -> matches(Value, <<"^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$">>);
is_format(<<"uuid">>, Value) -> matches(Value, ?UUID);
is_format(<<"date">>, Value)
->
	case matches(Value, <<"^\\d{4}-\\d{2}-\\d{2}$">>) of
		true
		->
			<<Y:4/binary, "-", M:2/binary, "-", D:2/binary>> = Value,
			calendar:valid_date(binary_to_integer(Y), binary_to_integer(M), binary_to_integer(D));
		false -> false
	end
;
is_format(<<"date-time">>, Value)
->
	try calendar:rfc3339_to_system_time(binary_to_list(Value)) of
		_ -> true
	catch
		_:_ -> false
	end
;
is_format(<<"ipv4">>, Value) -> element(1, inet:parse_ipv4strict_address(binary_to_list(Value))) =:= ok;
is_format(<<"ipv6">>, Value) -> element(1, inet:parse_ipv6strict_address(binary_to_list(Value))) =:= ok;
is_format(_Format, _Value) -> unknown.

%% JSON Schema counts characters, not bytes.
text_length(Text)
->
	case unicode:characters_to_list(Text) of
		Chars when is_list(Chars) -> length(Chars);
		_ -> byte_size(Text)
	end
.

pattern(Value, Schema, Path)
->
	case maps:find(<<"pattern">>, Schema) of
		{ok, Pattern} when is_binary(Pattern)
		->
			case matches(Value, Pattern) of
				true -> [];
				false -> [{Path, <<"must match the pattern ", Pattern/binary>>}]
			end;
		_ -> []
	end
.

%% Text that isn't valid UTF-8, or a pattern that doesn't compile, counts
%% as no match.
matches(Value, Pattern)
->
	try re:run(Value, Pattern, [unicode, {capture, none}]) of
		Result -> Result =:= match
	catch
		error:badarg -> false
	end
.

number_checks(Value, Schema, Path)
->
	lists:append([
		limit(Schema, <<"minimum">>, Value, at_least, Path, "must be at least "),
		limit(Schema, <<"maximum">>, Value, at_most, Path, "must be at most "),
		limit(Schema, <<"exclusiveMinimum">>, Value, above, Path, "must be greater than "),
		limit(Schema, <<"exclusiveMaximum">>, Value, below, Path, "must be less than "),
		limit(Schema, <<"multipleOf">>, Value, multiple, Path, "must be a multiple of ")])
.

array_checks(Value, Schema, Path, Doc)
->
	Count = length(Value),
	lists:append([
		limit(Schema, <<"minItems">>, Count, at_least, Path, {"must have at least ", "item", ""}),
		limit(Schema, <<"maxItems">>, Count, at_most, Path, {"must have at most ", "item", ""}),
		unique(Value, Schema, Path),
		item_problems(Value, Schema, Path, Doc)])
.

item_problems(Value, Schema, Path, Doc)
->
	Prefix = list(<<"prefixItems">>, Schema),
	Items = maps:get(<<"items">>, Schema, true),
	first_problems(item_checks(Value, 0, Prefix, Items), Path, Doc)
.

%% [{Index, Item, Schema}], with prefixItems' schemas for the first items.
item_checks([], _Index, _Prefix, _Items) -> [];
item_checks([Item | Rest], Index, [Sub | Prefix], Items)
->
	[{Index, Item, Sub} | item_checks(Rest, Index + 1, Prefix, Items)]
;
item_checks([Item | Rest], Index, [], Items) -> [{Index, Item, Items} | item_checks(Rest, Index + 1, [], Items)].

%% The problems of each {Key, Value, Schema} in turn, stopping once there
%% are ?MAX_PROBLEMS: only that many are listed (see details/2), and
%% checking a million bad items would take seconds.
first_problems(Checks, Path, Doc) -> first_problems(Checks, Path, Doc, [], 0).

first_problems([], _Path, _Doc, Acc, _Count) -> lists:append(lists:reverse(Acc));
first_problems(_Checks, _Path, _Doc, Acc, Count) when Count >= ?MAX_PROBLEMS -> lists:append(lists:reverse(Acc));
first_problems([{Key, Value, Schema} | Rest], Path, Doc, Acc, Count)
->
	Problems = check(Value, Schema, [Key | Path], Doc),
	first_problems(Rest, Path, Doc, [Problems | Acc], Count + length(Problems))
.

unique(Value, Schema, Path)
->
	case maps:get(<<"uniqueItems">>, Schema, false) =:= true andalso length(lists:usort(Value)) < length(Value) of
		true -> [{Path, <<"must not contain the same item twice">>}];
		false -> []
	end
.

object_checks(Value, Schema, Path, Doc)
->
	Properties = maps:get(<<"properties">>, Schema, #{}),
	Count = map_size(Value),
	lists:append([
		missing(Value, Schema, Path),
		known(Value, Properties, Path, Doc),
		additional(Value, Properties, Schema, Path, Doc),
		limit(Schema, <<"minProperties">>, Count, at_least, Path, {"must have at least ", "field", ""}),
		limit(Schema, <<"maxProperties">>, Count, at_most, Path, {"must have at most ", "field", ""})])
.

missing(Value, Schema, Path)
->
	[{[Name | Path], <<"is required">>} || Name <- list(<<"required">>, Schema), not maps:is_key(Name, Value)]
.

%% Fields that properties lists, against their own schemas.
known(Value, Properties, Path, Doc)
->
	Listed = [{Name, Item, Sub} || {Name, Item} <- maps:to_list(Value), {ok, Sub} <- [maps:find(Name, Properties)]],
	first_problems(Listed, Path, Doc)
.

%% Fields that properties doesn't list, against additionalProperties
%% (false: not allowed at all).
additional(Value, Properties, Schema, Path, Doc)
->
	case maps:get(<<"additionalProperties">>, Schema, true) of
		true -> [];
		Sub
		->
			Others = [{Name, Item, Sub} || {Name, Item} <- maps:to_list(Value), not maps:is_key(Name, Properties)],
			first_problems(Others, Path, Doc)
	end
.

%% One numeric keyword, compared with Actual: [] if it holds or the keyword
%% is absent. Text is "must be at least " (followed by the limit) or
%% {Before, Unit, After} for "must have at least 3 items".
limit(Schema, Keyword, Actual, Test, Path, Text)
->
	case maps:find(Keyword, Schema) of
		{ok, Limit} when is_number(Limit)
		->
			case holds(Test, Actual, Limit) of
				true -> [];
				false -> [{Path, limit_message(Text, show(Limit))}]
			end;
		_ -> []
	end
.

holds(at_least, Actual, Limit) -> Actual >= Limit;
holds(at_most, Actual, Limit) -> Actual =< Limit;
holds(above, Actual, Limit) -> Actual > Limit;
holds(below, Actual, Limit) -> Actual < Limit;
holds(multiple, Actual, Limit) -> is_multiple(Actual, Limit).

limit_message({Before, Unit, After}, Limit) -> iolist_to_binary([Before, count(Limit, Unit), After]);
limit_message(Before, Limit) -> iolist_to_binary([Before, Limit]).

is_multiple(Value, N) when is_integer(Value), is_integer(N), N > 0 -> Value rem N =:= 0;
is_multiple(Value, N) when N > 0
->
	Quotient = Value / N,
	abs(Quotient - round(Quotient)) < 1.0e-9
;
is_multiple(_Value, _N) -> true.

list(Keyword, Schema)
->
	case maps:get(Keyword, Schema, []) of
		List when is_list(List) -> List;
		_ -> []
	end
.

show(Value) -> iolist_to_binary(json:encode(Value)).

%% count(<<"1">>, "item") -> "1 item", count(<<"3">>, "item") -> "3 items"
count(<<"1">>, Word) -> ["1 ", Word];
count(N, Word) -> [N, " ", Word, "s"].

%% ---------------------------------------------------------------------
%% $ref and JSON pointers
%% ---------------------------------------------------------------------

resolve(Term = #{<<"$ref">> := Ref}, Doc)
->
	case lookup(Ref, Doc) of
		{ok, Target} -> resolve(Target, Doc);
		error -> Term
	end
;
resolve(Term, _Doc) -> Term.

%% <<"#/components/schemas/User">> -> {ok, the User schema}
lookup(<<"#/", Pointer/binary>>, Doc) -> walk(binary:split(Pointer, <<"/">>, [global]), Doc);
lookup(_Ref, _Doc) -> error.

walk([], Term) -> {ok, Term};
walk([Key | Keys], Map) when is_map(Map)
->
	case maps:find(unescape(Key), Map) of
		{ok, Term} -> walk(Keys, Term);
		error -> error
	end
;
walk(_Keys, _Term) -> error.

%% In a JSON pointer "~1" stands for "/" and "~0" for "~".
unescape(Key)
->
	Slashes = binary:replace(Key, <<"~1">>, <<"/">>, [global]),
	binary:replace(Slashes, <<"~0">>, <<"~">>, [global])
.

%% The path is built backwards while descending: [<<"name">>, 0, <<"tags">>]
%% is /tags/0/name.
pointer(Path) -> iolist_to_binary([["/", pointer_part(Part)] || Part <- lists:reverse(Path)]).

pointer_part(Index) when is_integer(Index) -> integer_to_binary(Index);
pointer_part(Name)
->
	Tildes = binary:replace(Name, <<"~">>, <<"~0">>, [global]),
	binary:replace(Tildes, <<"/">>, <<"~1">>, [global])
.
