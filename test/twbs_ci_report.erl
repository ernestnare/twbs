-module(twbs_ci_report).

%% An EUnit listener that turns failed and cancelled tests into GitHub
%% Actions error annotations. Anyone can read those on the run's page or
%% through GitHub's API; the job logs need a sign-in. Outside GitHub
%% Actions (GITHUB_ACTIONS is not "true") it does nothing.
%%
%%   eunit:test(Suites, [verbose, {report, {twbs_ci_report, []}}]).
%%
%% GitHub keeps 10 error annotations per step, and one of those is its own
%% "Process completed with exit code 1". So, once the tests are done, this
%% prints one annotation listing every failure, then the first ?DETAILED
%% failures one by one, at the file and line where each one failed.

-behaviour(eunit_listener).

-export([start/0, start/1]).
-export([init/1, handle_begin/3, handle_end/3, handle_cancel/3, terminate/2]).

-define(DETAILED, 8).
-define(DEPTH, 30).
-define(MAX_MESSAGE, 4000).

start() -> start([]).

start(Options) -> eunit_listener:start(?MODULE, Options).

%% The state: the failures so far, newest first, as {Name, File, Line, Text}.
init(_Options) -> [].

handle_begin(_Kind, _Data, Failures) -> Failures.

handle_end(test, Data, Failures)
->
	case proplists:get_value(status, Data) of
		{error, Exception} -> [failure(Data, Exception) | Failures];
		_ -> Failures
	end
;
handle_end(_Kind, _Data, Failures) -> Failures.

%% A test or group that was cancelled: timed out, its setup failed or its
%% process died. Plain skips (no reason) and cancels blamed on a subtask,
%% which is reported itself, are left out.
handle_cancel(_Kind, Data, Failures)
->
	case proplists:get_value(reason, Data) of
		undefined -> Failures;
		{blame, _} -> Failures;
		Reason -> [cancel(Data, Reason) | Failures]
	end
.

terminate(_Result, Failures)
->
	case {os:getenv("GITHUB_ACTIONS"), lists:reverse(Failures)} of
		{"true", [_ | _] = All} -> annotate(All);
		_ -> ok
	end
.

annotate(Failures)
->
	Lines = [[Name, place(File, Line)] || {Name, File, Line, _Text} <- Failures],
	Title = io_lib:format("~B EUnit tests failed", [length(Failures)]),
	command(undefined, 0, Title, lists:join("\n", Lines)),
	_ = [command(File, Line, Name, Text) || {Name, File, Line, Text} <- lists:sublist(Failures, ?DETAILED)],
	ok
.

place(undefined, _Line) -> "";
place(File, Line) -> io_lib:format(" at ~ts:~B", [File, Line]).

failure(Data, {Class, Reason, Stack})
->
	{File, Line} = location(Data, Reason, Stack),
	Text = [io_lib:format("~tw:~tP~n", [Class, Reason, ?DEPTH]), format_stack(Stack)],
	{name(Data, "a test"), File, Line, Text}
;
failure(Data, Other) -> {name(Data, "a test"), undefined, 0, io_lib:format("~tP", [Other, ?DEPTH])}.

cancel(Data, Reason)
->
	{Label, Detail, Stack} = cancel_reason(Reason),
	{File, Line} = location(Data, none, Stack),
	{[name(Data, "a test group"), ": ", Label], File, Line, [Detail, "\n", format_stack(Stack)]}
.

%% What a cancel was: a short label, the details and the stack, if any.
cancel_reason(timeout) -> {"timed out", "timed out", []};
cancel_reason({timeout, #{stacktrace := Stack}}) -> {"timed out", "timed out", Stack};
cancel_reason({abort, {Stage, {Class, Reason, Stack}}}) when is_atom(Stage), is_list(Stack)
->
	Label = string:replace(atom_to_list(Stage), "_", " ", all),
	{Label, io_lib:format("~ts: ~tw:~tP", [Label, Class, Reason, ?DEPTH]), Stack}
;
cancel_reason({startup, Reason})
->
	{"could not start", io_lib:format("could not start the test process: ~tP", [Reason, ?DEPTH]), []}
;
cancel_reason({exit, Reason})
->
	{"test process died", io_lib:format("the test process died: ~tP", [Reason, ?DEPTH]), []}
;
cancel_reason(Reason) -> {"cancelled", io_lib:format("cancelled: ~tP", [Reason, ?DEPTH]), []}.

%% EUnit's own frames say nothing about the test.
format_stack(Stack)
->
	Frames = [Frame || Frame = {M, _F, _A, _Info} <- Stack, not lists:prefix("eunit_", atom_to_list(M))],
	eunit_lib:format_stacktrace(Frames)
.

%% "module:function/arity (description)", with what of it EUnit knows.
name(Data, Unknown)
->
	Source = case proplists:get_value(source, Data) of
		{M, F, A} -> io_lib:format("~w:~w/~w", [M, F, A]);
		_ -> ""
	end,
	case {lists:flatten(Source), description(proplists:get_value(desc, Data))} of
		{"", ""} -> Unknown;
		{Where, ""} -> Where;
		{"", Desc} -> Desc;
		{Where, Desc} -> Where ++ " (" ++ Desc ++ ")"
	end
.

description(Desc) when is_binary(Desc) -> unicode:characters_to_list(Desc);
description(Desc) when is_list(Desc) -> lists:flatten(Desc);
description(_Desc) -> "".

%% Where it failed: an assertion's own module and line, else the first
%% stack frame in one of this project's files, else the test's source.
location(Data, Reason, Stack)
->
	Asserted = assertion(Reason),
	Frames = [{File, Line} || {M, _F, _A, Info} <- Stack, {line, Line} <- Info, (File = source_file(M)) =/= undefined],
	case {Asserted, Frames, proplists:get_value(source, Data)} of
		{{_, _} = Where, _, _} -> Where;
		{none, [Where | _], _} -> Where;
		{none, [], {M, _F, _A}} -> {source_file(M), proplists:get_value(line, Data, 0)};
		_ -> {undefined, 0}
	end
.

assertion({_Kind, Props}) when is_list(Props)
->
	case {proplists:get_value(module, Props), proplists:get_value(line, Props)} of
		{M, Line} when is_atom(M), M =/= undefined, is_integer(Line) ->
			case source_file(M) of
				undefined -> none;
				File -> {File, Line}
			end;
		_ -> none
	end
;
assertion(_Reason) -> none.

%% test/M.erl or src/M.erl, relative to the project folder the tests run in.
source_file(M)
->
	Candidates = [filename:join(Dir, atom_to_list(M) ++ ".erl") || Dir <- ["test", "src"]],
	case [File || File <- Candidates, filelib:is_regular(File)] of
		[File | _] -> File;
		[] -> undefined
	end
.

%% ::error file=F,line=L,title=T::Message, one line: GitHub's workflow
%% command, with %, CR and LF escaped (and : and , in the properties).
command(File, Line, Title, Message)
->
	Props = [{"file", File} || File =/= undefined] ++ [{"line", integer_to_list(Line)} || File =/= undefined, Line > 0],
	Fields = [[Key, "=", escape_property(Value)] || {Key, Value} <- Props ++ [{"title", Title}]],
	io:format("::error ~ts::~ts~n", [lists:join(",", Fields), escape(truncate(text(Message)))])
.

text(Text) -> unicode:characters_to_list(Text).

truncate(Text)
->
	case length(Text) > ?MAX_MESSAGE of
		true -> lists:sublist(Text, ?MAX_MESSAGE) ++ "...";
		false -> Text
	end
.

escape(Text) -> lists:append([escape_char(Char) || Char <- Text]).

escape_property(Text) -> lists:append([escape_property_char(Char) || Char <- text(Text)]).

escape_char($%) -> "%25";
escape_char($\r) -> "%0D";
escape_char($\n) -> "%0A";
escape_char(Char) -> [Char].

escape_property_char($:) -> "%3A";
escape_property_char($,) -> "%2C";
escape_property_char(Char) -> escape_char(Char).
