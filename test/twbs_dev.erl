-module(twbs_dev).

%% Development tasks, from an Erlang shell started in the project folder:
%%
%%   erl -pa ebin -pa test
%%   twbs_dev:build().       % compile src/ and test/ (the Emakefile), and
%%                           % write ebin/twbs.app from src/twbs.app.src
%%   twbs_dev:test().        % every EUnit suite in test/
%%   twbs_dev:dialyzer().    % type check src/; builds .dialyzer.plt the first time
%%
%% From a command prompt in one go:
%%
%%   erl -noshell -pa ebin -pa test -eval "twbs_dev:check()"
%%
%% The tests use ports 8099 and 8499, never 8080, so a server you have
%% running on 8080 is left alone.

-export([build/0, test/0, dialyzer/0, check/0]).

-define(PLT, ".dialyzer.plt").
-define(PLT_APPS, [erts, kernel, stdlib, crypto, public_key, asn1, ssl]).

-include_lib("kernel/include/file.hrl").

%% ebin goes on the code path by its full name first: from home/makefile a
%% relative -pa ebin points nowhere, and the compiler needs src/'s
%% modules there to check the tests' -behaviour attributes.
build()
->
	{ok, Cwd} = file:get_cwd(),
	true = code:add_patha(filename:absname("ebin")),
	ok = file:set_cwd("home/makefile"),
	Result = make:all([load]),
	ok = file:set_cwd(Cwd),
	ok = write_app_file(),
	Result
.

%% ebin/twbs.app: src/twbs.app.src with the modules filled in, as rebar3
%% does it, so the two builds share one description of the app.
write_app_file()
->
	{ok, [{application, twbs, Props}]} = file:consult("src/twbs.app.src"),
	Modules = lists:sort([list_to_atom(filename:basename(File, ".erl")) || File <- filelib:wildcard("src/*.erl")]),
	App = {application, twbs, lists:keystore(modules, 1, Props, {modules, Modules})},
	Text = io_lib:format("%% Written by twbs_dev:build() from src/twbs.app.src: change that one.~n~n~p.~n", [App]),
	file:write_file("ebin/twbs.app", Text)
.

%% Runs the suites, then removes the twbs_test_* folders they made in the
%% temp folder. The suites are named one by one rather than as {dir, "test"}:
%% for a folder, EUnit purges and reloads every module in it, this one too,
%% and purging kills a check/0 still running in the previous copy. On
%% GitHub Actions, twbs_ci_report also annotates the run with the failures.
test()
->
	Suites = [list_to_atom(filename:basename(File, ".beam")) || File <- filelib:wildcard("test/*_tests.beam")],
	Result = eunit:test(Suites, [verbose, {report, {twbs_ci_report, []}}]),
	Base = os:getenv("TEMP", os:getenv("TMPDIR", "/tmp")),
	_ = [remove_tmp(Dir) || Dir <- filelib:wildcard(filename:join(Base, "twbs_test_*"))],
	case Result of
		ok -> ok;
		_ -> error
	end
.

%% file:del_dir_r follows links and junctions and would delete what they
%% point to, so a folder that still holds one is left alone and reported.
remove_tmp(Dir)
->
	case has_link(Dir) of
		false -> file:del_dir_r(Dir);
		true -> io:format("left ~s in place: it contains a link~n", [Dir])
	end
.

has_link(Dir)
->
	case file:read_link_info(Dir) of
		{ok, #file_info{type = symlink}} -> true;
		{ok, #file_info{type = directory}}
		->
			{ok, Names} = file:list_dir(Dir),
			lists:any(fun has_link/1, [filename:join(Dir, Name) || Name <- Names]);
		_ -> false
	end
.

dialyzer()
->
	ok = ensure_plt(),
	Files = filelib:wildcard("src/*.erl"),
	Checks = [unmatched_returns, error_handling, unknown],
	Options = [{files, Files}, {from, src_code}, {init_plt, ?PLT}, {warnings, Checks}],
	Warnings = dialyzer:run(Options),
	[io:format("~ts", [dialyzer:format_warning(Warning, [{filename_opt, basename}])]) || Warning <- Warnings],
	io:format("dialyzer: ~B warnings~n", [length(Warnings)]),
	case Warnings of
		[] -> ok;
		_ -> error
	end
.

%% Build, test and type check; halts with 0 only when all three pass.
check()
->
	Build = build(),
	Test = test(),
	Dialyzer = dialyzer(),
	io:format("build: ~p, tests: ~p, dialyzer: ~p~n", [Build, Test, Dialyzer]),
	case {Build, Test, Dialyzer} of
		{up_to_date, ok, ok} -> halt(0);
		_ -> halt(1)
	end
.

%% The PLT holds the types of OTP itself; building it takes a few minutes,
%% so it is made once and kept (git ignores it).
ensure_plt()
->
	case filelib:is_regular(?PLT) of
		true -> ok;
		false
		->
			io:format("building ~s, this takes a few minutes...~n", [?PLT]),
			Dirs = [filename:join(code:lib_dir(App), "ebin") || App <- ?PLT_APPS],
			_ = dialyzer:run([{analysis_type, plt_build}, {files_rec, Dirs}, {output_plt, ?PLT}]),
			ok
	end
.
