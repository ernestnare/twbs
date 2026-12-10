-module(twbs_events).

-moduledoc """
Events from twbs for monitoring, shaped like the telemetry library's, so
a handler written for one fits the other:

```erlang
twbs_events:attach(my_logger, [[twbs, request, stop]], fun my_mod:handle_event/4, #{}).

handle_event([twbs, request, stop], #{duration := D}, #{status := S}, _Config) -> ...
```

A handler runs in the process that emits the event (usually a
connection's), so it should be quick. One that crashes is detached and
the crash logged, so it can't break requests.

## Events

```text
[twbs, request, start]       #{system_time, monotonic_time}
                             #{method, path, scheme, client, request_id}
[twbs, request, stop]        #{duration, response_bytes}  (duration in native units)
                             #{method, path, scheme, client, request_id, status}
[twbs, handler, exception]   #{}  #{module, kind, reason, stacktrace}
[twbs, handler, timeout]     #{timeout}  #{module}
[twbs, request, rate_limited]  #{}  #{client, reason => requests | auth_failures}
[twbs, auth, failure]        #{}  #{method, path, client, request_id, reason => no_token | bad_token}
[twbs, auth, blocked]        #{failures, seconds}  #{client}
[twbs, connection, refused]  #{}  #{reason => max_connections | max_client_connections}
```

`[twbs, auth, failure]` comes for every 401 on an auth path. no_token is
what browsers send before they know a path needs a token, so watch
bad_token for someone guessing. `[twbs, auth, blocked]` comes once, when
a client reaches the rate limit's auth_failures and is locked out of
auth paths for the seconds left in the window; it is logged as a warning
too.

Durations convert with `erlang:convert_time_unit(D, native, millisecond)`.
""".

-export([attach/4, detach/1, handlers/0, execute/3]).

-export_type([event/0, handler/0]).

-type event() :: [atom(), ...].
-type handler() :: fun((event(), map(), map(), term()) -> term()).

-define(KEY(Event), {?MODULE, Event}).
-define(IDS, {?MODULE, ids}).
-define(LOG, #{domain => [twbs]}).

-doc """
Attaches Handler to every event in Events under Id; one Id can be
attached only once.
""".
-spec attach(term(), [event()], handler(), term()) -> ok | {error, already_exists}.
attach(Id, Events, Handler, Config) when is_function(Handler, 4), is_list(Events)
->
	Ids = persistent_term:get(?IDS, #{}),
	case maps:is_key(Id, Ids) of
		true -> {error, already_exists};
		false
		->
			_ = [add(Event, {Id, Handler, Config}) || Event <- Events],
			persistent_term:put(?IDS, Ids#{Id => Events}),
			ok
	end
.

-doc "Detaches the handler attached under Id; `{error, not_found}` when there is none.".
-spec detach(term()) -> ok | {error, not_found}.
detach(Id)
->
	Ids = persistent_term:get(?IDS, #{}),
	case maps:find(Id, Ids) of
		{ok, Events}
		->
			_ = [remove(Event, Id) || Event <- Events],
			persistent_term:put(?IDS, maps:remove(Id, Ids)),
			ok;
		error -> {error, not_found}
	end
.

-doc "[{Id, Events}] for every attached handler.".
-spec handlers() -> [{term(), [event()]}].
handlers() -> maps:to_list(persistent_term:get(?IDS, #{})).

-doc """
Runs every handler attached to Event, in the calling process. twbs
emits its events with it.
""".
-spec execute(event(), map(), map()) -> ok.
execute(Event, Measurements, Metadata)
->
	_ = [run(Event, Measurements, Metadata, Handler) || Handler <- persistent_term:get(?KEY(Event), [])],
	ok
.

run(Event, Measurements, Metadata, {Id, Handler, Config})
->
	try
		Handler(Event, Measurements, Metadata, Config)
	catch
		Class:Reason:Stack
		->
			_ = detach(Id),
			logger:error("twbs: event handler ~p failed and was detached: ~p:~p ~p", [Id, Class, Reason, Stack], ?LOG)
	end
.

add(Event, Handler) -> persistent_term:put(?KEY(Event), persistent_term:get(?KEY(Event), []) ++ [Handler]).

remove(Event, Id)
->
	case [Handler || Handler = {Other, _, _} <- persistent_term:get(?KEY(Event), []), Other =/= Id] of
		[] -> _ = persistent_term:erase(?KEY(Event)), ok;
		Left -> persistent_term:put(?KEY(Event), Left)
	end
.
