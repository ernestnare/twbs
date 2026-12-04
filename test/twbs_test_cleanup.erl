-module(twbs_test_cleanup).

%% An EUnit listener that, once the tests are done, removes the twbs_test_*
%% folders they made in the temp folder (twbs_test_lib:tmp_dir/0). rebar.config
%% adds it to every rebar3 eunit run:
%%
%%   {eunit_opts, [..., {report, {twbs_test_cleanup, []}}]}.

-behaviour(eunit_listener).

-export([start/0, start/1]).
-export([init/1, handle_begin/3, handle_end/3, handle_cancel/3, terminate/2]).

-include_lib("kernel/include/file.hrl").

start() -> start([]).

start(Options) -> eunit_listener:start(?MODULE, Options).

init(_Options) -> none.

handle_begin(_Kind, _Data, State) -> State.

handle_end(_Kind, _Data, State) -> State.

handle_cancel(_Kind, _Data, State) -> State.

terminate(_Result, _State)
->
	Base = os:getenv("TEMP", os:getenv("TMPDIR", "/tmp")),
	_ = [remove(Dir) || Dir <- filelib:wildcard(filename:join(Base, "twbs_test_*"))],
	ok
.

%% file:del_dir_r follows links and junctions and would delete what they
%% point to, so a folder that still holds one is left alone and reported.
remove(Dir)
->
	case has_link(Dir) of
		false -> file:del_dir_r(Dir);
		true -> io:format("left ~ts in place: it contains a link~n", [Dir])
	end
.

has_link(Path)
->
	case file:read_link_info(Path) of
		{ok, #file_info{type = symlink}} -> true;
		{ok, #file_info{type = directory}}
		->
			case file:list_dir(Path) of
				{ok, Names} -> lists:any(fun has_link/1, [filename:join(Path, Name) || Name <- Names]);
				_ -> true
			end;
		_ -> false
	end
.
