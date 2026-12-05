-module(twbs_csrf).

-moduledoc """
Protection against cross-site request forgery for pages that log in
with cookies, turned on with the secret and csrf options:

```erlang
twbs:start(#{secret => {env, "TWBS_SECRET"}, session => #{}, csrf => true}).
```

Every request then carries a token, Req's csrf_token, which a page puts
into its forms or sends back as a header:

```text
<input type="hidden" name="_csrf" value="...csrf_token...">
fetch(url, {method: "POST", headers: {"X-CSRF-Token": token}})
```

A POST, PUT, PATCH or DELETE (any method but GET, HEAD, OPTIONS and
TRACE) that sends cookies must bring the token back, in the
X-CSRF-Token header or a _csrf form field (urlencoded, or multipart up
to max_body), or it gets 403. Requests with a Bearer token in the
Authorization header, or with no cookies at all, are let through: a page
on another site can't make a browser add those. Basic, Digest and NTLM
credentials don't count, as browsers send those by themselves.

The token is a random value signed with the secret, kept in the
twbs_csrf cookie (readable by the page's scripts, so they can send it).
Another site can neither read the cookie nor make up a token that
matches it. Over HTTPS the cookie is __Host-twbs_csrf: browsers take
such a cookie only from this very host over HTTPS, so a sibling
subdomain, or someone on the network rewriting plain HTTP, can't plant
a token pair of their own.

csrf_token in Req is the token masked with fresh random bytes, so every
page carries it differently and a compressed page can't give it away
bit by bit (BREACH). Both forms are taken back: the masked one from a
page, and the cookie's own value from a script.
""".

-behaviour(twbs_middleware).

-export([token/1]).

%% For twbs: the middleware hooks.
-export([request/2, response/3]).

-define(COOKIE, <<"twbs_csrf">>).
-define(HOST_COOKIE, <<"__Host-twbs_csrf">>).
-define(FIELD, <<"_csrf">>).
-define(HEADER, <<"x-csrf-token">>).
-define(SAFE, ['GET', 'HEAD', 'OPTIONS', 'TRACE']).

-doc """
The token for a page to send back (Req's csrf_token); undefined when
the csrf option is off.
""".
-spec token(twbs:request()) -> binary() | undefined.
token(Req) -> maps:get(csrf_token, Req, undefined).

-doc """
The middleware step: 403 for a request that must bring the token back
and doesn't; otherwise the request goes on with its csrf_token.
""".
-spec request(twbs:request(), term()) -> {continue, twbs:request()} | {stop, twbs:response()}.
request(Req = #{method := Method, headers := Headers}, _Opts)
->
	Existing = valid(twbs_cookie:get(cookie_name(Req), Req)),
	Token = case Existing of
		undefined -> new_token();
		_ -> Existing
	end,
	Next = Req#{csrf_token => mask(Token)},
	case not needs_token(Method, Headers) orelse (Existing =/= undefined andalso brought_back(Req, Existing)) of
		true -> {continue, Next};
		false -> {stop, twbs_http:error_page(403, twbs_http:error_format(Headers))}
	end
.

%% The token the request carries, masked or not, against the cookie's, in
%% constant time.
brought_back(Req, Token)
->
	case submitted(Req) of
		Submitted when is_binary(Submitted) -> same(Submitted, Token) orelse same(unmask(Submitted), Token);
		undefined -> false
	end
.

same(A, B) when is_binary(A), is_binary(B), byte_size(A) =:= byte_size(B) -> crypto:hash_equals(A, B);
same(_A, _B) -> false.

cookie_name(#{scheme := https}) -> ?HOST_COOKIE;
cookie_name(_Req) -> ?COOKIE.

%% base64url of Pad followed by Pad xor Token, with a new Pad each time.
mask(Token)
->
	Pad = crypto:strong_rand_bytes(byte_size(Token)),
	base64:encode(<<Pad/binary, (crypto:exor(Pad, Token))/binary>>, #{mode => urlsafe, padding => false})
.

unmask(Masked)
->
	try base64:decode(Masked, #{mode => urlsafe, padding => false}) of
		Bytes when byte_size(Bytes) rem 2 =:= 0, byte_size(Bytes) > 0
		->
			Half = byte_size(Bytes) div 2,
			<<Pad:Half/binary, Xored/binary>> = Bytes,
			crypto:exor(Pad, Xored);
		_ -> undefined
	catch
		_:_ -> undefined
	end
.

-doc "A new token goes out as the cookie with the answer.".
-spec response(twbs:request(), twbs:response(), term()) -> twbs:response().
response(Req = #{csrf_token := Masked}, Response = {Status, Headers, Body}, _Opts)
->
	Token = unmask(Masked),
	case twbs_cookie:get(cookie_name(Req), Req) of
		Token -> Response;
		_
		->
			Secure = maps:get(scheme, Req, http) =:= https,
			Cookie = twbs_cookie:set(cookie_name(Req), Token, #{http_only => false, secure => Secure}),
			{Status, [Cookie | Headers], Body}
	end
;
response(_Req, Response, _Opts) -> Response.

needs_token(Method, Headers)
->
	not lists:member(Method, ?SAFE)
		andalso lists:keymember(<<"cookie">>, 1, Headers)
		andalso not bearer(Headers)
.

%% Browsers add Basic, Digest and NTLM credentials to a request by
%% themselves, as they do cookies, so only a Bearer token shows that the
%% page's own script sent it.
bearer(Headers)
->
	case lists:keyfind(<<"authorization">>, 1, Headers) of
		{_, <<Scheme:7/binary, _/binary>>} -> twbs_text:lower(Scheme) =:= <<"bearer ">>;
		_ -> false
	end
.

new_token() -> twbs_session:sign(base64:encode(crypto:strong_rand_bytes(24), #{mode => urlsafe, padding => false})).

valid(Cookie)
->
	case twbs_session:verify(Cookie) of
		{ok, _} -> Cookie;
		error -> undefined
	end
.

%% The token the request brought back: the header, else a form field.
submitted(Req = #{headers := Headers})
->
	case lists:keyfind(?HEADER, 1, Headers) of
		{_, Token} -> twbs_text:trim(Token);
		false -> form_field(Req)
	end
.

form_field(Req = #{body := Body, headers := Headers})
->
	Type = case lists:keyfind(<<"content-type">>, 1, Headers) of
		{_, Value} -> twbs_text:lower(Value);
		false -> <<>>
	end,
	case Type of
		<<"application/x-www-form-urlencoded", _/binary>> -> urlencoded_field(Body);
		<<"multipart/form-data", _/binary>> -> multipart_field(Req);
		_ -> undefined
	end
.

urlencoded_field(Body)
->
	try uri_string:dissect_query(Body) of
		Pairs when is_list(Pairs) -> proplists:get_value(?FIELD, Pairs);
		_ -> undefined
	catch
		_:_ -> undefined
	end
.

multipart_field(Req)
->
	case maps:is_key(body_file, Req) orelse twbs_multipart:parse(Req) of
		{ok, Parts} -> first_field(Parts);
		_ -> undefined
	end
.

first_field([#{name := ?FIELD, body := Value} | _]) when is_binary(Value) -> Value;
first_field([_ | Parts]) -> first_field(Parts);
first_field([]) -> undefined.
