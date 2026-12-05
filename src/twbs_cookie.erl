-module(twbs_cookie).

-moduledoc """
Cookies for handlers:

```erlang
Theme = twbs_cookie:get(<<"theme">>, Req, <<"light">>),
{200, [twbs_cookie:set(<<"theme">>, <<"dark">>, #{max_age => 31536000}) | Headers], Body}
{200, [twbs_cookie:delete(<<"theme">>, #{}) | Headers], Body}
```

`set/3` starts from safe settings: Path=/, HttpOnly and SameSite=Lax.
Options: path, domain, max_age (seconds), secure (true over HTTPS
only), http_only, same_site (lax | strict | none; none needs secure).
A name must be an HTTP token and a value must not hold spaces, quotes,
commas, semicolons, backslashes or control characters: base64url or
percent-encode anything else.
""".

-export([parse/1, get/2, get/3, set/3, delete/2]).

-export_type([options/0]).

-type options() :: #{
	path => iodata(),
	domain => iodata(),
	max_age => integer(),
	secure => boolean(),
	http_only => boolean(),
	same_site => lax | strict | none}.

-doc """
Every cookie the request sent, as #{Name => Value}. Of two with the same
name the first counts, as browsers send the most specific path first.
""".
-spec parse(twbs:request() | [{binary(), binary()}]) -> #{binary() => binary()}.
parse(#{headers := Headers}) -> parse(Headers);
parse(Headers) when is_list(Headers)
->
	Pairs = [pair(Part) || {<<"cookie">>, Value} <- Headers, Part <- binary:split(Value, <<";">>, [global])],
	lists:foldl(fun keep_first/2, #{}, [Pair || Pair = {Name, _} <- Pairs, Name =/= <<>>])
.

keep_first({Name, Value}, Cookies)
->
	case maps:is_key(Name, Cookies) of
		true -> Cookies;
		false -> Cookies#{Name => Value}
	end
.

pair(Part)
->
	case binary:split(twbs_text:trim(Part), <<"=">>) of
		[Name, Value] -> {twbs_text:trim(Name), unquote(twbs_text:trim(Value))};
		[_Name] -> {<<>>, <<>>}
	end
.

unquote(<<"\"", Rest/binary>>) when byte_size(Rest) > 0, binary_part(Rest, byte_size(Rest), -1) =:= <<"\"">>
->
	binary:part(Rest, 0, byte_size(Rest) - 1)
;
unquote(Value) -> Value.

-doc "The value of the cookie Name in the request, or undefined.".
-spec get(binary(), twbs:request()) -> binary() | undefined.
get(Name, Req) -> get(Name, Req, undefined).

-doc "The value of the cookie Name in the request, or Default.".
-spec get(binary(), twbs:request(), Default) -> binary() | Default.
get(Name, Req, Default) -> maps:get(iolist_to_binary(Name), parse(Req), Default).

-doc "A Set-Cookie header for a handler's answer.".
-spec set(iodata(), iodata(), options()) -> {string(), binary()}.
set(Name0, Value0, Opts)
->
	Name = iolist_to_binary(Name0),
	Value = iolist_to_binary(Value0),
	check(token, Name),
	check(value, Value),
	Settings = maps:merge(#{path => <<"/">>, http_only => true, same_site => lax}, Opts),
	{"Set-Cookie", iolist_to_binary([Name, "=", Value, attributes(Settings)])}
.

-doc """
Tells the browser to forget the cookie; path and domain must be the
ones it was set with.
""".
-spec delete(iodata(), options()) -> {string(), binary()}.
delete(Name, Opts) -> set(Name, <<>>, maps:merge(Opts, #{max_age => 0})).

attributes(Settings)
->
	[
		[["; Path=", Path] || {ok, Path} <- [maps:find(path, Settings)]],
		[["; Domain=", Domain] || {ok, Domain} <- [maps:find(domain, Settings)]],
		[["; Max-Age=", integer_to_list(max(0, Age))] || {ok, Age} <- [maps:find(max_age, Settings)]],
		[["; Expires=", twbs_http:http_date(expires(Age))] || {ok, Age} <- [maps:find(max_age, Settings)]],
		["; Secure" || maps:get(secure, Settings, false)],
		["; HttpOnly" || maps:get(http_only, Settings)],
		same_site(maps:get(same_site, Settings))]
.

%% Max-Age is what browsers go by; Expires too for old ones.
expires(Age) -> erlang:system_time(second) + max(0, Age).

same_site(lax) -> "; SameSite=Lax";
same_site(strict) -> "; SameSite=Strict";
same_site(none) -> "; SameSite=None".

check(token, Name) when Name =/= <<>>
->
	case lists:all(fun token_char/1, binary_to_list(Name)) of
		true -> ok;
		false -> error({bad_cookie_name, Name})
	end
;
check(token, Name) -> error({bad_cookie_name, Name});
check(value, Value)
->
	case lists:all(fun value_char/1, binary_to_list(Value)) of
		true -> ok;
		false -> error({bad_cookie_value, Value})
	end
.

%% RFC 6265, 4.1.1.
token_char(Char) when Char =< 32; Char >= 127 -> false;
token_char(Char) -> not lists:member(Char, "()<>@,;:\\\"/[]?={}").

value_char(Char) when Char =< 32; Char >= 127 -> false;
value_char(Char) -> not lists:member(Char, "\",;\\").
