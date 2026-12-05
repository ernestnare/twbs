-module(twbs_cors).

-moduledoc """
CORS: preflight answers and the Access-Control headers.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([add_cors/3, is_preflight/2, preflight_response/2]).

-include("../include/twbs.hrl").

%% ---------------------------------------------------------------------
%% CORS: twbs answers preflight requests itself, and client_loop adds the
%% Access-Control headers to every response for an allowed Origin.
%% ---------------------------------------------------------------------

is_preflight(_Req, false) -> false;
is_preflight(#{method := 'OPTIONS', headers := Headers}, Cors)
->
	twbs_conn:header(<<"access-control-request-method">>, Headers) =/= undefined
		andalso allowed_origin(twbs_conn:header(<<"origin">>, Headers), Cors) =/= none
;
is_preflight(_Req, _Cors) -> false.

preflight_response(Headers, #{max_age := MaxAge})
->
	Requested = twbs_conn:header(<<"access-control-request-headers">>, Headers),
	Allow = [
		{"Access-Control-Allow-Methods", "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS"},
		{"Access-Control-Allow-Headers", allowed_headers(Requested)},
		{"Access-Control-Max-Age", integer_to_list(MaxAge)}],
	{204, Allow, <<>>}
.

%% The header names the page asked for, keeping only the characters a
%% header name can have.
allowed_headers(undefined) -> "Authorization, Content-Type";
allowed_headers(Requested) -> << <<C>> || <<C>> <= Requested, header_name_char(C) >>.

header_name_char(C) when C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9 -> true;
header_name_char(C) -> lists:member(C, "-, ").

%% none, or the Access-Control-Allow-Origin value for this Origin.
allowed_origin(undefined, _Cors) -> none;
allowed_origin(_Origin, #{origins := any}) -> <<"*">>;
allowed_origin(Origin, #{origins := Origins})
->
	case lists:member(twbs_text:lower(Origin), Origins) of
		true -> Origin;
		false -> none
	end
.

add_cors(Response, _Headers, false) -> Response;
add_cors(Response = {Status, RespHeaders, Body}, Headers, Cors)
->
	case allowed_origin(twbs_conn:header(<<"origin">>, Headers), Cors) of
		none -> Response;
		Origin -> {Status, cors_headers(Origin) ++ RespHeaders, Body}
	end
.

cors_headers(<<"*">>) -> [{"Access-Control-Allow-Origin", "*"}, {"Access-Control-Expose-Headers", ?CORS_EXPOSE}];
cors_headers(Origin)
->
	[{"Access-Control-Allow-Origin", Origin}, {"Vary", "Origin"}, {"Access-Control-Expose-Headers", ?CORS_EXPOSE}]
.
