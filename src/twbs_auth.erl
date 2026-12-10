-module(twbs_auth).

-moduledoc """
Bearer-token auth for the paths under an auth prefix.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([authorized/3, check_auth/4]).

-include("../include/twbs.hrl").

%% ---------------------------------------------------------------------
%% Auth: bearer tokens for the paths under an auth prefix
%% ---------------------------------------------------------------------

-doc """
ok, or the answer for a request that may not go on: 401 without one of
the tokens, 429 (even with a good token) for a client that has already
failed auth_failures times in this rate window.
""".
check_auth(Req = #{headers := Headers}, Segments, #{auth := Auth, rate_limit := Rate}, Fmt)
->
	case authorized(Segments, Headers, Auth) of
		open -> ok;
		Result
		->
			Client = maps:get(client, Req, undefined),
			case {twbs_limits:auth_blocked(Client, Rate), Result} of
				{{limited, Wait}, _} -> twbs_limits:too_many_requests(Client, Wait, auth_failures, Fmt);
				{ok, granted} -> ok;
				{ok, denied}
				->
					refused(Req, Headers),
					twbs_limits:count_auth_failure(Client, Rate),
					unauthorized(Fmt)
			end
	end
.

%% An event for every refused token, so monitoring can see someone
%% guessing. no_token is what a browser sends before it knows the path
%% needs one; bad_token is a token that isn't one of the path's.
refused(Req, Headers)
->
	Reason = case bearer_token(twbs_conn:header(<<"authorization">>, Headers)) of
		undefined -> no_token;
		_Token -> bad_token
	end,
	Meta = maps:with([method, path, client, request_id], Req),
	twbs_events:execute([twbs, auth, failure], #{}, Meta#{reason => Reason})
.

-doc """
open when no auth prefix covers the path; otherwise granted or denied by
the tokens of the longest prefix that does (prefixes may have :name
segments, as routes do).
""".
authorized(_Segments, _Headers, []) -> open;
authorized(Segments, Headers, Auth)
->
	Covering = [{twbs_router:rank(Prefix), Hashes} || {Prefix, Hashes} <- Auth, covers(Prefix, Segments)],
	case lists:keysort(1, Covering) of
		[] -> open;
		Matches
		->
			{_, Hashes} = lists:last(Matches),
			case bearer_token(twbs_conn:header(<<"authorization">>, Headers)) of
				undefined -> denied;
				Token -> granted(lists:member(twbs:token_hash(Token), Hashes))
			end
	end
.

covers(Prefix, Segments) -> twbs_router:match(Prefix, Segments) =/= nomatch.

granted(true) -> granted;
granted(false) -> denied.

%% "Bearer abc" -> <<"abc">>; the word Bearer in any case.
bearer_token(Value) when is_binary(Value), byte_size(Value) > 7
->
	<<Scheme:7/binary, Token/binary>> = Value,
	case twbs_text:lower(Scheme) of
		<<"bearer ">> -> twbs_text:trim(Token);
		_ -> undefined
	end
;
bearer_token(_Value) -> undefined.

unauthorized(Fmt)
->
	{401, Headers, Body} = twbs_http:error_page(401, Fmt),
	{401, [{"WWW-Authenticate", "Bearer realm=\"twbs\""} | Headers], Body}
.
