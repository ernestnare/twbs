-module(twbs_test_middleware).

%% A middleware for the tests: rewrites /old/... to /t/..., stops requests
%% with X-Block, crashes on X-Crash, and tags every answer with
%% X-Middleware: Opts, so the order the layers ran in shows.

-behaviour(twbs_middleware).

-export([request/2, response/3]).

request(Req = #{path := <<"/old/", Rest/binary>>}, _Opts) -> {continue, Req#{path := <<"/t/", Rest/binary>>}};
request(Req = #{headers := Headers}, Opts)
->
	case {lists:keymember(<<"x-block">>, 1, Headers), lists:keymember(<<"x-crash">>, 1, Headers)} of
		{true, _} -> {stop, {403, [{"Content-Type", "text/plain"}, {"X-Blocked-By", Opts}], <<"blocked\n">>}};
		{_, true} -> error(middleware_boom);
		_ -> {continue, Req}
	end
.

response(_Req, {Status, Headers, Body}, Opts) -> {Status, [{"X-Middleware", Opts} | Headers], Body}.
