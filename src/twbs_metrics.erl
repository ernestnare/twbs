-module(twbs_metrics).

%% Request metrics for twbs, served at /metrics in Prometheus' text format
%% when the metrics option is on. Counting is lock-free (counters), so it
%% costs every request almost nothing.
%%
%%   twbs_requests_total{class="2xx"}       requests answered, by status class
%%   twbs_request_duration_seconds_sum       time spent answering them
%%   twbs_request_duration_seconds_count
%%   twbs_response_bytes_total               body bytes sent
%%   twbs_rate_limited_total                 requests answered 429
%%   twbs_handler_timeouts_total             handlers stopped after handler_timeout
%%   twbs_open_connections                   connections open right now

-export([init/0, observe/3, count/1, render/1]).

-define(REF, {?MODULE, counters}).

%% One slot per counter.
-define(CLASS_1XX, 1).
-define(CLASS_2XX, 2).
-define(CLASS_3XX, 3).
-define(CLASS_4XX, 4).
-define(CLASS_5XX, 5).
-define(DURATION_MS, 6).
-define(REQUESTS, 7).
-define(BYTES, 8).
-define(RATE_LIMITED, 9).
-define(HANDLER_TIMEOUTS, 10).
-define(SLOTS, 10).

%% Made once per VM and kept across server restarts, so counts don't jump
%% back to zero (what Prometheus expects of a counter while the VM runs).
-spec init() -> ok.
init()
->
	case persistent_term:get(?REF, undefined) of
		undefined -> persistent_term:put(?REF, counters:new(?SLOTS, [write_concurrency]));
		_Ref -> ok
	end
.

-spec observe(100..599, non_neg_integer(), non_neg_integer()) -> ok.
observe(Status, Bytes, Ms)
->
	case persistent_term:get(?REF, undefined) of
		undefined -> ok;
		Ref
		->
			counters:add(Ref, Status div 100, 1),
			counters:add(Ref, ?REQUESTS, 1),
			counters:add(Ref, ?DURATION_MS, Ms),
			counters:add(Ref, ?BYTES, Bytes)
	end
.

-spec count(rate_limited | handler_timeout) -> ok.
count(Event)
->
	case persistent_term:get(?REF, undefined) of
		undefined -> ok;
		Ref -> counters:add(Ref, slot(Event), 1)
	end
.

slot(rate_limited) -> ?RATE_LIMITED;
slot(handler_timeout) -> ?HANDLER_TIMEOUTS.

%% The text format: https://prometheus.io/docs/instrumenting/exposition_formats/
-spec render(non_neg_integer()) -> iodata().
render(OpenConnections)
->
	Ref = persistent_term:get(?REF),
	Get = [counters:get(Ref, Slot) || Slot <- lists:seq(1, ?SLOTS)],
	[C1, C2, C3, C4, C5, DurationMs, Requests, Bytes, Limited, Timeouts] = Get,
	Classes = [{"1xx", C1}, {"2xx", C2}, {"3xx", C3}, {"4xx", C4}, {"5xx", C5}],
	[
		help("twbs_requests_total", "Requests answered, by status class.", counter),
		[["twbs_requests_total{class=\"", Class, "\"} ", integer_to_list(N), "\n"] || {Class, N} <- Classes],
		help("twbs_request_duration_seconds", "Time spent answering requests.", summary),
		["twbs_request_duration_seconds_sum ", float_to_list(DurationMs / 1000, [{decimals, 3}]), "\n"],
		["twbs_request_duration_seconds_count ", integer_to_list(Requests), "\n"],
		help("twbs_response_bytes_total", "Response body bytes sent.", counter),
		["twbs_response_bytes_total ", integer_to_list(Bytes), "\n"],
		help("twbs_rate_limited_total", "Requests answered 429 by the rate limit.", counter),
		["twbs_rate_limited_total ", integer_to_list(Limited), "\n"],
		help("twbs_handler_timeouts_total", "Handlers stopped after handler_timeout.", counter),
		["twbs_handler_timeouts_total ", integer_to_list(Timeouts), "\n"],
		help("twbs_open_connections", "Connections open right now.", gauge),
		["twbs_open_connections ", integer_to_list(OpenConnections), "\n"]]
.

help(Name, Text, Type) -> ["# HELP ", Name, " ", Text, "\n# TYPE ", Name, " ", atom_to_list(Type), "\n"].
