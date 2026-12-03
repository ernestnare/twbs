-module(twbs_validate_tests).

%% The JSON Schema checker on its own, then request validation through a
%% running server with twbs_test_handler's OpenAPI description.

-include_lib("eunit/include/eunit.hrl").

-import(twbs_test_lib, [req/3, req/4, form/1]).

-define(JSON, {"Content-Type", "application/json"}).
-define(KEY, {"X-Api-Key", "key-42"}).
-define(FORM, {"Content-Type", "multipart/form-data; boundary=XyZ"}).

%% ---------------------------------------------------------------------
%% twbs_validate:schema/3
%% ---------------------------------------------------------------------

problems(Schema, Value) -> twbs_validate:schema(Schema, Value, #{}).

type_test()
->
	?assertEqual([], problems(#{<<"type">> => <<"string">>}, <<"x">>)),
	?assertEqual([{<<>>, <<"must be string">>}], problems(#{<<"type">> => <<"string">>}, 5)),
	?assertEqual([], problems(#{<<"type">> => [<<"string">>, <<"null">>]}, null)),
	?assertEqual([], problems(#{<<"type">> => <<"integer">>}, 2.0)),
	?assertMatch([_], problems(#{<<"type">> => <<"integer">>}, 2.5))
.

limits_test()
->
	?assertEqual([{<<>>, <<"must be at least 1 character long">>}], problems(#{<<"minLength">> => 1}, <<>>)),
	?assertEqual([{<<>>, <<"must be at most 3">>}], problems(#{<<"maximum">> => 3}, 4)),
	?assertEqual([{<<>>, <<"must be greater than 0">>}], problems(#{<<"exclusiveMinimum">> => 0}, 0)),
	?assertEqual([], problems(#{<<"multipleOf">> => 0.5}, 1.5)),
	?assertMatch([_], problems(#{<<"multipleOf">> => 0.5}, 1.3))
.

object_test()
->
	Schema = #{
		<<"type">> => <<"object">>,
		<<"required">> => [<<"name">>],
		<<"additionalProperties">> => false,
		<<"properties">> => #{<<"name">> => #{<<"type">> => <<"string">>}}},
	?assertEqual([], problems(Schema, #{<<"name">> => <<"Ada">>})),
	?assertEqual([{<<"/name">>, <<"is required">>}], problems(Schema, #{})),
	?assertEqual([{<<"/age">>, <<"is not allowed">>}], problems(Schema, #{<<"name">> => <<"Ada">>, <<"age">> => 3}))
.

array_test()
->
	Schema = #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"integer">>}, <<"uniqueItems">> => true},
	?assertEqual([], problems(Schema, [1, 2])),
	?assertEqual([{<<"/1">>, <<"must be integer">>}], problems(Schema, [1, <<"x">>])),
	?assertEqual([{<<>>, <<"must not contain the same item twice">>}], problems(Schema, [1, 1]))
.

combinators_test()
->
	Integer = #{<<"type">> => <<"integer">>},
	?assertEqual([], problems(#{<<"anyOf">> => [Integer, #{<<"type">> => <<"string">>}]}, <<"x">>)),
	?assertMatch([_], problems(#{<<"oneOf">> => [#{<<"type">> => <<"number">>}, Integer]}, 1)),
	?assertMatch([_], problems(#{<<"not">> => #{<<"type">> => <<"null">>}}, null)),
	?assertEqual([{<<>>, <<"must be one of: \"a\", \"b\"">>}], problems(#{<<"enum">> => [<<"a">>, <<"b">>]}, <<"c">>))
.

%% Checking stops at about 50 problems, however many items are wrong.
many_problems_test()
->
	Strings = #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"string">>}},
	Problems = problems(Strings, lists:duplicate(10000, 1)),
	?assert(length(Problems) >= 50 andalso length(Problems) < 100),
	?assertEqual({<<"/0">>, <<"must be string">>}, hd(Problems)),
	Closed = #{<<"type">> => <<"object">>, <<"additionalProperties">> => false},
	Fields = maps:from_list([{integer_to_binary(N), N} || N <- lists:seq(1, 10000)]),
	?assert(length(problems(Closed, Fields)) < 100)
.

ref_test()
->
	Doc = #{<<"components">> => #{<<"schemas">> => #{<<"Id">> => #{<<"type">> => <<"integer">>}}}},
	Ref = #{<<"$ref">> => <<"#/components/schemas/Id">>},
	?assertEqual([], twbs_validate:schema(Ref, 7, Doc)),
	?assertMatch([_], twbs_validate:schema(Ref, <<"7">>, Doc)),
	Missing = twbs_validate:schema(#{<<"$ref">> => <<"#/nope">>}, 7, Doc),
	?assertMatch([{<<>>, <<"has a schema that refers to", _/binary>>}], Missing)
.

%% ---------------------------------------------------------------------
%% Requests through a running server
%% ---------------------------------------------------------------------

request_test_() -> {setup, fun setup/0, fun cleanup/1, fun tests/1}.

setup()
->
	{ok, _} = twbs:start(#{port => twbs_test_lib:port(), routes => [{"/t", twbs_test_handler}]}),
	ok
.

cleanup(ok) -> twbs:stop().

tests(ok)
->
	[
		{"parameters converted and handed over", ?_test(params())},
		{"parameter problems listed together", ?_test(bad_params())},
		{"literal path beats a template", ?_test(literal_path())},
		{"valid body handed over as json", ?_test(good_body())},
		{"every body problem listed", ?_test(bad_body())},
		{"long problem lists cut short", ?_test(many_problems())},
		{"Content-Type checked", ?_test(content_type())},
		{"form fields converted and handed over", ?_test(good_form())},
		{"form problems listed together", ?_test(bad_form())},
		{"validate => false", ?_test(switched_off())}
	]
.

params()
->
	{200, _, Body} = req("GET", "/t/items?limit=10&active=true&tag=red&tag=green", [?KEY]),
	#{<<"params">> := Params} = json:decode(Body),
	Expected = #{
		<<"limit">> => 10,
		<<"active">> => true,
		<<"tag">> => [<<"red">>, <<"green">>],
		<<"X-Api-Key">> => <<"key-42">>},
	?assertEqual(Expected, Params)
.

bad_params()
->
	{400, _, Body} = req("GET", "/t/items?limit=500&active=yes&tag=blue", [{"X-Api-Key", "nope"}]),
	#{<<"details">> := Details} = json:decode(Body),
	?assertEqual(4, length(Details)),
	?assertMatch({400, _, _}, req("GET", "/t/items", [])),
	?assertMatch({400, _, _}, req("GET", "/t/items/0", []))
.

literal_path()
->
	{200, _, Me} = req("GET", "/t/items/me", []),
	?assertMatch(#{<<"params">> := #{}}, json:decode(Me)),
	{200, _, Seven} = req("GET", "/t/items/7", []),
	?assertMatch(#{<<"params">> := #{<<"id">> := 7}}, json:decode(Seven))
.

good_body()
->
	Item = iolist_to_binary([
		<<"{\"name\":\"ab\",\"size\":1.5,\"tags\":[\"x\",\"y\"],\"point\":[1,2],">>,
		<<"\"kind\":\"a\",\"code\":\"ABC\",\"note\":\"n\",\"owner\":{\"id\":1},\"extra\":\"s\"}">>]),
	{200, _, Body} = req("POST", "/t/items", [?JSON], Item),
	?assertMatch(#{<<"json">> := #{<<"name">> := <<"ab">>}}, json:decode(Body))
.

bad_body()
->
	Item = iolist_to_binary([
		<<"{\"name\":\"abcdefg\",\"size\":1.3,\"tags\":[\"x\",\"x\",1,\"z\"],\"point\":[1,\"2\",3],">>,
		<<"\"kind\":\"c\",\"code\":\"abc\",\"note\":null,\"owner\":{},\"extra\":7}">>]),
	{422, _, Body} = req("POST", "/t/items", [?JSON], Item),
	#{<<"details">> := Details} = json:decode(Body),
	Fields = lists:sort([Field || #{<<"field">> := Field} <- Details]),
	Expected = [
		<<"/code">>, <<"/kind">>, <<"/name">>, <<"/note">>, <<"/owner/id">>, <<"/point/1">>,
		<<"/point/2">>, <<"/size">>, <<"/tags">>, <<"/tags">>, <<"/tags/2">>, <<"/extra">>],
	?assertEqual(lists:sort(Expected), Fields),
	?assertMatch({400, _, _}, req("POST", "/t/items", [?JSON], <<"{\"name\":">>)),
	?assertMatch({400, _, _}, req("POST", "/t/items", [?JSON], <<"{\"name\":\"ab\"} x">>)),
	?assertMatch({422, _, _}, req("POST", "/t/items", [?JSON], <<"[1,2]">>)),
	%% Making an integer of a million digits takes a second of CPU: more
	%% than 1000 are refused before that.
	{400, _, TooLong} = req("POST", "/t/items", [?JSON], long_size(1001)),
	#{<<"details">> := [#{<<"message">> := Message}]} = json:decode(TooLong),
	?assertEqual(<<"has a number longer than 1000 digits">>, Message),
	{Status, _, _} = req("POST", "/t/items", [?JSON], long_size(1000)),
	?assertNotEqual(400, Status),
	Huge = long_size(900000),
	{Micros, {400, _, _}} = timer:tc(fun twbs_test_lib:req/4, ["POST", "/t/items", [?JSON], Huge]),
	?assert(Micros < 500000)
.

%% 250000 tags of the wrong type: one problem each would be a 16 MB answer
%% after seconds of work. 50 are listed, then a note that there were more.
many_problems()
->
	Tags = lists:join(",", lists:duplicate(250000, "1")),
	Item = iolist_to_binary(["{\"name\":\"ab\",\"tags\":[", Tags, "]}"]),
	{Micros, {422, _, Body}} = timer:tc(fun twbs_test_lib:req/4, ["POST", "/t/items", [?JSON], Item]),
	?assert(Micros < 1000000),
	?assert(byte_size(Body) < 10000),
	#{<<"details">> := Details} = json:decode(Body),
	?assertEqual(51, length(Details)),
	?assertEqual(<<"only the first 50 problems are listed">>, maps:get(<<"message">>, lists:last(Details)))
.

long_size(Digits) -> iolist_to_binary(["{\"name\":\"ab\",\"size\":", binary:copy(<<"9">>, Digits), "}"]).

content_type()
->
	?assertMatch({415, _, _}, post_item("application/x-www-form-urlencoded", <<"a=1">>)),
	?assertMatch({200, _, _}, post_item("text/plain", <<"hello">>)),
	?assertMatch({200, _, _}, post_item("application/json; charset=utf-8", <<"{\"name\":\"ab\",\"size\":1}">>))
.

post_item(Type, Body) -> req("POST", "/t/items", [{"Content-Type", Type}], Body).

good_form()
->
	Fields = [
		{<<"title">>, none, <<"Hello">>},
		{<<"count">>, none, <<"3">>},
		{<<"tags">>, none, <<"a">>},
		{<<"tags">>, none, <<"b">>},
		{<<"file">>, <<"notes.txt">>, <<"some text">>}],
	{200, _, Body} = req("POST", "/t/forms", [?FORM], form(Fields)),
	Expected = #{
		<<"title">> => <<"Hello">>,
		<<"count">> => 3,
		<<"tags">> => [<<"a">>, <<"b">>],
		<<"file">> => <<"notes.txt">>},
	?assertEqual(#{<<"form">> => Expected, <<"parts">> => 5}, json:decode(Body))
.

%% Every problem at once: too long, not a number, not in the list, not
%% allowed, and the file missing. Then broken form data and a wrong type.
bad_form()
->
	Fields = [
		{<<"title">>, none, <<"Much too long">>},
		{<<"count">>, none, <<"zero">>},
		{<<"tags">>, none, <<"c">>},
		{<<"extra">>, none, <<"x">>}],
	{422, _, Body} = req("POST", "/t/forms", [?FORM], form(Fields)),
	#{<<"details">> := Details} = json:decode(Body),
	Problems = lists:sort([Field || #{<<"field">> := Field} <- Details]),
	?assertEqual([<<"/count">>, <<"/extra">>, <<"/file">>, <<"/tags/0">>, <<"/title">>], Problems),
	?assertMatch({400, _, _}, req("POST", "/t/forms", [?FORM], <<"--XyZ\r\nno end">>)),
	?assertMatch({415, _, _}, req("POST", "/t/forms", [{"Content-Type", "application/json"}], <<"{}">>))
.

switched_off()
->
	ok = twbs:stop(),
	{ok, _} = twbs:start(#{port => twbs_test_lib:port(), routes => [{"/t", twbs_test_handler}], validate => false}),
	{200, _, Body} = req("GET", "/t/items?limit=500", []),
	?assertMatch(#{<<"params">> := <<"none">>}, json:decode(Body)),
	ok = twbs:stop(),
	{ok, _} = twbs:start(#{port => twbs_test_lib:port(), routes => [{"/t", twbs_test_handler}]})
.
