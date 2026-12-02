-module(twbs_log).

%% The logger formatter for twbs's handlers (the console, and the
%% access_log file). The log_format option picks the form:
%%
%%   text   one plain line per event; a request looks like
%%          127.0.0.1 http GET /api/users 200 86 1ms "curl/8.18.0" 1f3a9c0e5b7d2468
%%   json   one JSON object per line, for log collectors:
%%          {"time":"2026-12-02T10:00:00.123456Z","level":"notice","type":"access",
%%           "client":"127.0.0.1","method":"GET","path":"/api/users","status":200,
%%           "bytes":86,"ms":1,"agent":"curl/8.18.0","request_id":"1f3a9c0e5b7d2468",...}
%%          other events: {"time":...,"level":"error","msg":"..."}
%%
%% A request is logged as a report (a map with type => access) in domain
%% [twbs, access], so a handler of your own can read its fields directly.

-export([format/2]).

-spec format(logger:log_event(), logger:formatter_config()) -> unicode:chardata().
format(#{level := Level, msg := Msg, meta := Meta}, Config)
->
	Time = maps:get(time, Meta, erlang:system_time(microsecond)),
	case maps:get(format, Config, text) of
		json -> [json_line(Level, Msg, Time), "\n"];
		text -> [stamp(Time, maps:get(time, Config, false)), text_line(Msg), "\n"]
	end
.

%% ---------------------------------------------------------------------
%% text
%% ---------------------------------------------------------------------

stamp(Time, true) -> [rfc3339(Time), " "];
stamp(_Time, false) -> [].

text_line({report, Access = #{type := access}})
->
	#{client := Client, scheme := Scheme, method := Method, path := Path, status := Status} = Access,
	#{bytes := Bytes, ms := Ms, agent := Agent, request_id := Id} = Access,
	Fields = [Client, atom_to_list(Scheme), text(Method), text(Path), integer_to_list(Status), integer_to_list(Bytes)],
	[lists:join(" ", Fields), " ", integer_to_list(Ms), "ms \"", text(Agent), "\" ", text(Id)]
;
text_line(Msg) -> one_line(message(Msg)).

%% Crash reports print terms over several lines; keep each event on one.
one_line(Text) -> re:replace(Text, "\\n\\s*", " ", [global, unicode, {return, binary}]).

%% ---------------------------------------------------------------------
%% json
%% ---------------------------------------------------------------------

json_line(Level, {report, Access = #{type := access}}, Time)
->
	Fields = maps:map(fun json_value/2, Access),
	json:encode(Fields#{time => rfc3339(Time), level => Level})
;
json_line(Level, Msg, Time) -> json:encode(#{time => rfc3339(Time), level => Level, msg => one_line(message(Msg))}).

json_value(_Key, Value) when is_integer(Value); is_atom(Value) -> Value;
json_value(_Key, Value) -> text(Value).

%% ---------------------------------------------------------------------

%% The text of an event, as UTF-8.
message({string, String}) -> text(String);
message({report, Report}) -> text(io_lib:format("~0tp", [Report]));
message({Format, Args}) -> text(io_lib:format(Format, Args)).

%% Anything printable as valid UTF-8: bytes from clients that aren't UTF-8
%% are read as Latin-1.
text(Value) when is_atom(Value) -> atom_to_binary(Value);
text(Value) -> unicode:characters_to_binary(clean(Value)).

clean(Bytes) when is_binary(Bytes) -> twbs_text:utf8(Bytes);
clean(List) when is_list(List) -> [clean(Part) || Part <- List];
clean(Char) when is_integer(Char) -> Char.

rfc3339(Microseconds)
->
	list_to_binary(calendar:system_time_to_rfc3339(Microseconds, [{unit, microsecond}, {offset, "Z"}]))
.
