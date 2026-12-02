-module(twbs_csrf).

%% Protection against cross-site request forgery for pages that log in
%% with cookies, turned on with the secret and csrf options:
%%
%%   twbs:start(#{secret => {env, "TWBS_SECRET"}, session => #{}, csrf => true}).
%%
%% Every request then carries a token, Req's csrf_token, which a page puts
%% into its forms or sends back as a header:
%%
%%   <input type="hidden" name="_csrf" value="...csrf_token...">
%%   fetch(url, {method: "POST", headers: {"X-CSRF-Token": token}})
%%
%% A POST, PUT, PATCH or DELETE (any method but GET, HEAD, OPTIONS and
%% TRACE) that sends cookies must bring the token back, in the
%% X-CSRF-Token header or a _csrf form field (urlencoded, or multipart up
%% to max_body), or it gets 403. Requests with an Authorization header, or
%% with no cookies at all, are let through: a page on another site can't
%% make a browser add those.
%%
%% The token is a random value signed with the secret, kept in the
%% twbs_csrf cookie (readable by the page's scripts, so they can send it).
%% Another site can neither read the cookie nor make up a token that
%% matches it.

-behaviour(twbs_middleware).

-export([token/1]).

%% For twbs: the middleware hooks.
-export([request/2, response/3]).

-define(COOKIE, <<"twbs_csrf">>).
-define(FIELD, <<"_csrf">>).
-define(HEADER, <<"x-csrf-token">>).
-define(SAFE, ['GET', 'HEAD', 'OPTIONS', <<"TRACE">>]).

-spec token(twbs:request()) -> binary() | undefined.
token(Req) -> maps:get(csrf_token, Req, undefined).

-spec request(twbs:request(), term()) -> {continue, twbs:request()} | {stop, twbs:response()}.
request(Req = #{method := Method, headers := Headers}, _Opts)
->
	Existing = valid(twbs_cookie:get(?COOKIE, Req)),
	Token = case Existing of
		undefined -> new_token();
		_ -> Existing
	end,
	Next = Req#{csrf_token => Token},
	case not needs_token(Method, Headers) orelse (Existing =/= undefined andalso submitted(Req) =:= Existing) of
		true -> {continue, Next};
		false -> {stop, twbs_http:error_page(403, twbs_http:error_format(Headers))}
	end
.

%% A new token goes out as the cookie with the answer.
-spec response(twbs:request(), twbs:response(), term()) -> twbs:response().
response(Req = #{csrf_token := Token}, Response = {Status, Headers, Body}, _Opts)
->
	case twbs_cookie:get(?COOKIE, Req) of
		Token -> Response;
		_
		->
			Secure = maps:get(scheme, Req, http) =:= https,
			Cookie = twbs_cookie:set(?COOKIE, Token, #{http_only => false, secure => Secure}),
			{Status, [Cookie | Headers], Body}
	end
;
response(_Req, Response, _Opts) -> Response.

needs_token(Method, Headers)
->
	not lists:member(Method, ?SAFE)
		andalso lists:keymember(<<"cookie">>, 1, Headers)
		andalso not lists:keymember(<<"authorization">>, 1, Headers)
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
