-module(twbs_session_tests).

%% Cookies, signed sessions and CSRF tokens.

-include_lib("eunit/include/eunit.hrl").

-import(twbs_test_lib, [req/2, req/3, req/4, header/2]).

-define(SECRET, <<"0123456789abcdef0123456789abcdef">>).
-define(JSON, {"Content-Type", "application/json"}).

%% ---------------------------------------------------------------------
%% twbs_cookie on its own
%% ---------------------------------------------------------------------

parse_test()
->
	Headers = [{<<"cookie">>, <<"a=1; b=\"two\"; a=3; junk; =x">>}, {<<"cookie">>, <<" c = 4 ">>}],
	?assertEqual(#{<<"a">> => <<"1">>, <<"b">> => <<"two">>, <<"c">> => <<"4">>}, twbs_cookie:parse(Headers)),
	Req = #{headers => Headers},
	?assertEqual(<<"1">>, twbs_cookie:get(<<"a">>, Req)),
	?assertEqual(undefined, twbs_cookie:get(<<"nope">>, Req)),
	?assertEqual(<<"d">>, twbs_cookie:get("nope", Req, <<"d">>)),
	?assertEqual(#{}, twbs_cookie:parse(#{headers => []}))
.

set_test()
->
	Plain = <<"theme=dark; Path=/; HttpOnly; SameSite=Lax">>,
	?assertEqual({"Set-Cookie", Plain}, twbs_cookie:set("theme", "dark", #{})),
	{"Set-Cookie", Full} = twbs_cookie:set(<<"id">>, <<"x">>, #{
		path => "/app",
		domain => "example.com",
		max_age => 60,
		secure => true,
		http_only => false,
		same_site => strict}),
	?assertMatch(<<"id=x; Path=/app; Domain=example.com; Max-Age=60; Expires=", _/binary>>, Full),
	?assertMatch({_, _}, binary:match(Full, <<" GMT; Secure; SameSite=Strict">>)),
	?assertEqual(nomatch, binary:match(Full, <<"HttpOnly">>)),
	{"Set-Cookie", Gone} = twbs_cookie:delete("theme", #{}),
	?assertMatch(<<"theme=; Path=/; Max-Age=0; ", _/binary>>, Gone),
	?assertError({bad_cookie_name, <<"a b">>}, twbs_cookie:set("a b", "x", #{})),
	?assertError({bad_cookie_value, <<"x;y">>}, twbs_cookie:set("a", "x;y", #{})),
	?assertError({bad_cookie_name, <<>>}, twbs_cookie:set("", "x", #{}))
.

%% ---------------------------------------------------------------------
%% Options
%% ---------------------------------------------------------------------

options_test()
->
	Port = #{port => twbs_test_lib:port()},
	?assertEqual({error, {missing_option, secret}}, twbs:start(Port#{session => #{}})),
	?assertEqual({error, {missing_option, secret}}, twbs:start(Port#{csrf => true})),
	?assertEqual({error, {bad_option, secret, shorter_than_32_bytes}}, twbs:start(Port#{secret => <<"short">>})),
	NoSecret = Port#{secret => {env, "TWBS_NO_SUCH_SECRET"}},
	?assertEqual({error, {missing_secret, "TWBS_NO_SUCH_SECRET"}}, twbs:start(NoSecret)),
	Secret = Port#{secret => ?SECRET},
	?assertEqual({error, {unknown_session_option, color}}, twbs:start(Secret#{session => #{color => red}})),
	?assertEqual({error, {bad_session_option, max_age}}, twbs:start(Secret#{session => #{max_age => 0}})),
	?assertEqual({error, {bad_session_option, same_site}}, twbs:start(Secret#{session => #{same_site => sometimes}}))
.

%% ---------------------------------------------------------------------
%% Sessions and CSRF through a running server
%% ---------------------------------------------------------------------

server_test_() -> {setup, fun start/0, fun stop/1, fun tests/1}.

start()
->
	Opts = #{
		port => twbs_test_lib:port(),
		docroot => twbs_test_lib:tmp_dir(),
		routes => [{"/t", twbs_test_handler}],
		secret => ?SECRET,
		session => #{max_age => 60},
		csrf => true},
	{ok, _} = twbs:start(Opts),
	ok
.

stop(ok) -> twbs:stop().

tests(ok)
->
	[
		{"signed sessions", ?_test(sessions())},
		{"CSRF tokens", ?_test(csrf())}
	]
.

sessions()
->
	%% No cookie, no session. (No cookies at all, so no CSRF token needed.)
	{200, _, Empty} = req("GET", "/t/session"),
	?assertMatch(#{<<"session">> := #{}}, json:decode(Empty)),
	{200, Set, _} = req("POST", "/t/session", [?JSON], <<"{\"user\":42}">>),
	Cookie = set_cookie(<<"twbs_session">>, Set),
	?assertMatch({_, _}, binary:match(Cookie, <<"; Path=/; Max-Age=60; ">>)),
	?assertMatch({_, _}, binary:match(Cookie, <<"; HttpOnly; SameSite=Lax">>)),
	Value = cookie_value(Cookie),
	?assertEqual(#{<<"user">> => 42}, session([{"Cookie", ["twbs_session=", Value]}])),
	%% Changed by the client: no session.
	[Payload, Mac] = binary:split(Value, <<".">>),
	Forged = base64:encode(<<"{\"d\":{\"user\":1},\"e\":9999999999}">>, #{mode => urlsafe, padding => false}),
	?assertEqual(#{}, session([{"Cookie", ["twbs_session=", Forged, ".", Mac]}])),
	?assertEqual(#{}, session([{"Cookie", ["twbs_session=", Payload, ".x", Mac]}])),
	?assertEqual(#{}, session([{"Cookie", "twbs_session=garbage"}])),
	%% Expired, though signed with the right secret.
	Old = base64:encode(<<"{\"d\":{\"user\":7},\"e\":1}">>, #{mode => urlsafe, padding => false}),
	?assertEqual(#{}, session([{"Cookie", ["twbs_session=", twbs_session:sign(Old)]}])),
	%% Logging out deletes the cookie. A request with cookies needs the
	%% CSRF token, so take one first.
	{200, Got, Body} = req("GET", "/t/session"),
	#{<<"csrf">> := Token} = json:decode(Body),
	Csrf = cookie_value(set_cookie(<<"twbs_csrf">>, Got)),
	Both = {"Cookie", ["twbs_session=", Value, "; twbs_csrf=", Csrf]},
	{204, Cleared, _} = req("DELETE", "/t/session", [Both, {"X-CSRF-Token", Token}]),
	?assertMatch(<<"twbs_session=; Path=/; Max-Age=0; ", _/binary>>, set_cookie(<<"twbs_session">>, Cleared))
.

csrf()
->
	{200, Got, Body} = req("GET", "/t/session"),
	#{<<"csrf">> := Token} = json:decode(Body),
	Cookie = set_cookie(<<"twbs_csrf">>, Got),
	%% Readable by scripts, so a page can send it back.
	?assertEqual(nomatch, binary:match(Cookie, <<"HttpOnly">>)),
	Raw = cookie_value(Cookie),
	%% The page's token is masked, freshly for every answer (BREACH).
	?assertNotEqual(Raw, Token),
	Jar = {"Cookie", ["twbs_csrf=", Raw]},
	{200, _, Again1} = req("GET", "/t/session", [Jar]),
	#{<<"csrf">> := Token1} = json:decode(Again1),
	?assertNotEqual(Token, Token1),
	%% Either masked token, or the cookie's own value, is taken back.
	?assertMatch({200, _, _}, req("POST", "/t/x", [Jar, {"X-CSRF-Token", Token1}], <<"{}">>)),
	?assertMatch({200, _, _}, req("POST", "/t/x", [Jar, {"X-CSRF-Token", Raw}], <<"{}">>)),
	%% With cookies, an unsafe method needs the token back...
	?assertMatch({403, _, _}, req("POST", "/t/x", [Jar, ?JSON], <<"{}">>)),
	?assertMatch({403, _, _}, req("POST", "/t/x", [Jar, {"X-CSRF-Token", "wrong"}], <<"{}">>)),
	?assertMatch({200, _, _}, req("POST", "/t/x", [Jar, {"X-CSRF-Token", Token}], <<"{}">>)),
	Form = {"Content-Type", "application/x-www-form-urlencoded"},
	?assertMatch({200, _, _}, req("POST", "/t/x", [Jar, Form], ["a=1&_csrf=", uri_string:quote(Token)])),
	?assertMatch({403, _, _}, req("POST", "/t/x", [Jar, Form], <<"a=1&_csrf=nope">>)),
	Multipart = twbs_test_lib:form([{<<"_csrf">>, none, Token}, {<<"a">>, none, <<"1">>}]),
	MultipartType = {"Content-Type", "multipart/form-data; boundary=XyZ"},
	?assertMatch({200, _, _}, req("POST", "/t/x", [Jar, MultipartType], Multipart)),
	%% ...and it must be the one in the cookie, a token of ours or not.
	{200, OtherGot, _} = req("GET", "/t/session"),
	Other = cookie_value(set_cookie(<<"twbs_csrf">>, OtherGot)),
	?assertMatch({403, _, _}, req("POST", "/t/x", [Jar, {"X-CSRF-Token", Other}], <<"{}">>)),
	%% A cookie that isn't ours counts as none.
	MadeUp = [{"Cookie", "twbs_csrf=made.up"}, {"X-CSRF-Token", "made.up"}],
	?assertMatch({403, _, _}, req("POST", "/t/x", MadeUp, <<>>)),
	%% Safe methods, bearer tokens and requests without cookies pass.
	{200, Again, _} = req("GET", "/t/x", [Jar]),
	?assertEqual(undefined, set_cookie(<<"twbs_csrf">>, Again)),
	?assertMatch({200, _, _}, req("POST", "/t/x", [Jar, {"Authorization", "Bearer x"}], <<"{}">>)),
	?assertMatch({200, _, _}, req("POST", "/t/x", [?JSON], <<"{}">>)),
	{Trace, _, _} = req("TRACE", "/t/x", [Jar]),
	?assertNotEqual(403, Trace),
	%% Browsers send Basic credentials by themselves, as they do cookies.
	?assertMatch({403, _, _}, req("POST", "/t/x", [Jar, {"Authorization", "Basic dXNlcjpwYXNz"}], <<"{}">>))
.

session(Headers)
->
	{200, _, Body} = req("GET", "/t/session", Headers),
	#{<<"session">> := Session} = json:decode(Body),
	Session
.

%% The Set-Cookie header for Name, or undefined.
set_cookie(Name, Headers)
->
	Prefix = <<Name/binary, "=">>,
	case [Value || {<<"set-cookie">>, Value} <- Headers, binary:match(Value, Prefix) =:= {0, byte_size(Prefix)}] of
		[Value | _] -> Value;
		[] -> undefined
	end
.

cookie_value(SetCookie)
->
	[Pair | _] = binary:split(SetCookie, <<";">>),
	[_, Value] = binary:split(Pair, <<"=">>),
	Value
.
