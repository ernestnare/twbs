-module(twbs_limits).

-moduledoc """
Rate limits per client, failed logins included.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([auth_blocked/2, count_auth_failure/2, rate_check/2, rate_key/1, sweep/1,
	too_many_requests/4]).

-include("../include/twbs.hrl").

%% ---------------------------------------------------------------------
%% Rate limits: a counter per client per window of per seconds in ?RATES,
%% keyed {Kind, Ip, Window}. Windows that have ended are swept every per
%% seconds by the server.
%% ---------------------------------------------------------------------

-doc """
ok, or {limited, Seconds} once the client has made more than requests
requests in this window (Seconds until the window ends).
""".
rate_check(_Client, false) -> ok;
rate_check(undefined, _Rate) -> ok;
rate_check(Client, #{requests := Max, per := Per})
->
	{Window, Wait} = rate_window(Per),
	Key = {requests, rate_key(Client), Window},
	case catch ets:update_counter(?RATES, Key, 1, {Key, 0}) of
		Count when is_integer(Count), Count > Max -> {limited, Wait};
		_ -> ok
	end
.

auth_blocked(_Client, false) -> ok;
auth_blocked(undefined, _Rate) -> ok;
auth_blocked(Client, #{auth_failures := Max, per := Per})
->
	{Window, Wait} = rate_window(Per),
	case catch ets:lookup(?RATES, {auth, rate_key(Client), Window}) of
		[{_, Count}] when Count >= Max -> {limited, Wait};
		_ -> ok
	end
.

-doc """
Counts a refused token. The failure that reaches auth_failures locks the
client out until the window ends: that is logged, and is an event.
""".
count_auth_failure(_Client, false) -> ok;
count_auth_failure(undefined, _Rate) -> ok;
count_auth_failure(Client, #{per := Per, auth_failures := Max})
->
	{Window, Wait} = rate_window(Per),
	Key = {auth, rate_key(Client), Window},
	case catch ets:update_counter(?RATES, Key, 1, {Key, 0}) of
		Max -> locked_out(Client, Max, Wait);
		_ -> ok
	end
.

%% Once per client and window: the counter passes Max only once.
locked_out(Client, Failures, Wait)
->
	Format = "twbs: ~s locked out of auth paths for ~B s after ~B refused tokens",
	logger:warning(Format, [inet:ntoa(Client), Wait, Failures], ?LOG),
	twbs_events:execute([twbs, auth, blocked], #{failures => Failures, seconds => Wait}, #{client => Client})
.

-doc """
Who a counter is for. An IPv6 client usually has a whole /64 to pick
addresses from, so the /64 is counted; an IPv4 address mapped into IPv6
(::ffff:a.b.c.d) counts as that IPv4 address.
""".
rate_key({0, 0, 0, 0, 0, 16#ffff, High, Low}) -> {High bsr 8, High band 255, Low bsr 8, Low band 255};
rate_key({A, B, C, D, _, _, _, _}) -> {A, B, C, D, 0, 0, 0, 0};
rate_key(Ipv4) -> Ipv4.

%% {the window this second is in, seconds until it ends}
rate_window(Per)
->
	Now = erlang:system_time(second),
	{Now div Per, Per - Now rem Per}
.

-doc """
The 429 for a client over a limit: Reason is requests (the rate limit)
or auth_failures (locked out after refused tokens).
""".
too_many_requests(Client, Wait, Reason, Fmt)
->
	twbs_events:execute([twbs, request, rate_limited], #{}, #{client => Client, reason => Reason}),
	{429, Headers, Body} = twbs_http:error_page(429, Fmt),
	{429, [{"Retry-After", integer_to_list(Wait)} | Headers], Body}
.


-doc "Drops the counters of every window before the current one.".
sweep(Per)
->
	{Current, _Wait} = rate_window(Per),
	_ = ets:select_delete(?RATES, [{{{'_', '_', '$1'}, '_'}, [{'<', '$1', Current}], [true]}]),
	ok
.
