-module(twbs_metrics).

-moduledoc """
Request metrics for twbs, served at /metrics in Prometheus' text format
when the metrics option is on. The counts come from twbs_events (this
module is an ordinary handler of them) and are lock-free (counters),
so they cost every request almost nothing.

```text
twbs_requests_total{class="2xx"}       requests answered, by status class
twbs_request_duration_seconds_sum       time spent answering them
twbs_request_duration_seconds_count
twbs_response_bytes_total               body bytes sent
twbs_rate_limited_total                 requests answered 429
twbs_handler_timeouts_total             handlers stopped after handler_timeout
twbs_auth_failures_total{reason="..."}  tokens refused: no_token, bad_token
twbs_auth_lockouts_total                clients locked out after refused tokens
twbs_open_connections                   connections open right now
```
""".

-export([init/0, handle_event/4, render/1]).

-define(REF, {?MODULE, counters}).

%% One slot per counter.
-define(CLASS_1XX, 1).
-define(CLASS_2XX, 2).
-define(CLASS_3XX, 3).
-define(CLASS_4XX, 4).
-define(CLASS_5XX, 5).
-define(DURATION_US, 6).
-define(REQUESTS, 7).
-define(BYTES, 8).
-define(RATE_LIMITED, 9).
-define(HANDLER_TIMEOUTS, 10).
-define(NO_TOKEN, 11).
-define(BAD_TOKEN, 12).
-define(LOCKOUTS, 13).
-define(SLOTS, 13).

-define(EVENTS, [
	[twbs, request, stop],
	[twbs, request, rate_limited],
	[twbs, handler, timeout],
	[twbs, auth, failure],
	[twbs, auth, blocked]]).

-doc """
The counters are made, and the handler attached, once per VM and kept
across server restarts, so counts don't jump back to zero (what
Prometheus expects of a counter while the VM runs). Counters an older
version of this module made with fewer slots are made again.
""".
-spec init() -> ok.
init()
->
	case persistent_term:get(?REF, undefined) of
		undefined -> new_counters();
		Ref
		->
			case counters:info(Ref) of
				#{size := Size} when Size < ?SLOTS -> new_counters();
				_ -> ok
			end
	end,
	_ = twbs_events:attach(?MODULE, ?EVENTS, fun ?MODULE:handle_event/4, persistent_term:get(?REF)),
	ok
.

new_counters() -> persistent_term:put(?REF, counters:new(?SLOTS, [write_concurrency])).

-doc "The `twbs_events` handler that counts.".
-spec handle_event(twbs_events:event(), map(), map(), counters:counters_ref()) -> ok.
handle_event([twbs, request, stop], #{duration := Duration, response_bytes := Bytes}, #{status := Status}, Ref)
->
	counters:add(Ref, Status div 100, 1),
	counters:add(Ref, ?REQUESTS, 1),
	counters:add(Ref, ?DURATION_US, erlang:convert_time_unit(Duration, native, microsecond)),
	counters:add(Ref, ?BYTES, Bytes)
;
handle_event([twbs, request, rate_limited], _Measurements, _Meta, Ref) -> counters:add(Ref, ?RATE_LIMITED, 1);
handle_event([twbs, handler, timeout], _Measurements, _Meta, Ref) -> counters:add(Ref, ?HANDLER_TIMEOUTS, 1);
handle_event([twbs, auth, failure], _Measurements, #{reason := no_token}, Ref) -> counters:add(Ref, ?NO_TOKEN, 1);
handle_event([twbs, auth, failure], _Measurements, _Meta, Ref) -> counters:add(Ref, ?BAD_TOKEN, 1);
handle_event([twbs, auth, blocked], _Measurements, _Meta, Ref) -> counters:add(Ref, ?LOCKOUTS, 1).

-doc "In Prometheus' [text format](https://prometheus.io/docs/instrumenting/exposition_formats/).".
-spec render(non_neg_integer()) -> iodata().
render(OpenConnections)
->
	Ref = persistent_term:get(?REF),
	Get = [counters:get(Ref, Slot) || Slot <- lists:seq(1, ?SLOTS)],
	[C1, C2, C3, C4, C5, DurationUs, Requests, Bytes, Limited, Timeouts, NoToken, BadToken, Lockouts] = Get,
	Classes = [{"1xx", C1}, {"2xx", C2}, {"3xx", C3}, {"4xx", C4}, {"5xx", C5}],
	[
		help("twbs_requests_total", "Requests answered, by status class.", counter),
		[["twbs_requests_total{class=\"", Class, "\"} ", integer_to_list(N), "\n"] || {Class, N} <- Classes],
		help("twbs_request_duration_seconds", "Time spent answering requests.", summary),
		["twbs_request_duration_seconds_sum ", float_to_list(DurationUs / 1000000, [{decimals, 6}]), "\n"],
		["twbs_request_duration_seconds_count ", integer_to_list(Requests), "\n"],
		help("twbs_response_bytes_total", "Response body bytes sent.", counter),
		["twbs_response_bytes_total ", integer_to_list(Bytes), "\n"],
		help("twbs_rate_limited_total", "Requests answered 429 by the rate limit.", counter),
		["twbs_rate_limited_total ", integer_to_list(Limited), "\n"],
		help("twbs_handler_timeouts_total", "Handlers stopped after handler_timeout.", counter),
		["twbs_handler_timeouts_total ", integer_to_list(Timeouts), "\n"],
		help("twbs_auth_failures_total", "Tokens refused on auth paths, missing or wrong.", counter),
		["twbs_auth_failures_total{reason=\"no_token\"} ", integer_to_list(NoToken), "\n"],
		["twbs_auth_failures_total{reason=\"bad_token\"} ", integer_to_list(BadToken), "\n"],
		help("twbs_auth_lockouts_total", "Clients locked out after too many refused tokens.", counter),
		["twbs_auth_lockouts_total ", integer_to_list(Lockouts), "\n"],
		help("twbs_open_connections", "Connections open right now.", gauge),
		["twbs_open_connections ", integer_to_list(OpenConnections), "\n"]]
.

help(Name, Text, Type) -> ["# HELP ", Name, " ", Text, "\n# TYPE ", Name, " ", atom_to_list(Type), "\n"].
