-module(twbs_sup).

-moduledoc """
Supervisor for the users_api store and the twbs server.

```erlang
twbs_sup:start().                  % HTTP on 8080 with /api/users and /demo
twbs_sup:start(#{port => 8099}).
twbs_sup:start(#{https => #{certfile => "certs/localhost-cert.pem",
                            keyfile => "certs/localhost-key.pem"}}).
twbs_sup:stop().
```

The map holds twbs options (see `twbs`), plus users_file for where
users_api keeps its data (default data/users.dets). If it has no
routes, the server gets /api/users -> users_api and /demo -> twbs_demo.

`start/0,1` do not link to the caller, so an error in the shell does not
take the whole tree down. `start_link/0,1` link; use them from an
application or a parent supervisor.

## What happens when something fails
one_for_one: users_api and twbs are restarted on their own, so a crash
in one doesn't touch the other. twbs gets its routes back from the
routes option on every restart; users_api reopens its file, so its
users are still there. More than 5 restarts in 10 seconds means something is badly
wrong (a port taken, a certificate gone), and the supervisor gives up
and stops.

Both children are transient: restarted after a crash, but
`twbs:stop()` and `users_api:stop()` still stop them for good.

users_api starts first so the store is there before the first request,
and twbs stops first on shutdown so no request finds the store gone.
""".

-behaviour(supervisor).

-export([start/0, start/1, start_link/0, start_link/1, stop/0, init/1]).

-define(DEFAULT_ROUTES, [{"/api/users", users_api}, {"/demo", twbs_demo}]).

%% ---------------------------------------------------------------------
%% API
%% ---------------------------------------------------------------------

-type options() :: #{users_file => file:filename_all(), atom() => term()}.

-doc "Starts the tree with the default options, not linked to the caller.".
-spec start() -> {ok, pid()} | {error, term()}.
start() -> start(#{}).

-doc "Starts the tree with Opts (see above), not linked to the caller.".
%% Trap exits while starting: if a child fails to start, the supervisor
%% exits, and a linked caller that doesn't trap exits would die with it.
%% proc_lib removes that exit message when start_link returns an error.
-spec start(options()) -> {ok, pid()} | {error, term()}.
start(Opts)
->
	Trap = process_flag(trap_exit, true),
	Result = start_link(Opts),
	case Result of
		{ok, Pid} -> unlink(Pid);
		_ -> ok
	end,
	process_flag(trap_exit, Trap),
	Result
.

-doc "As `start/0`, but linked to the caller.".
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() -> start_link(#{}).

-doc "As `start/1`, but linked to the caller.".
-spec start_link(options()) -> {ok, pid()} | {error, term()}.
start_link(Opts)
->
	UsersOpts = case maps:find(users_file, Opts) of
		{ok, File} -> #{file => File};
		error -> #{}
	end,
	TwbsOpts = maps:merge(#{routes => ?DEFAULT_ROUTES}, maps:remove(users_file, Opts)),
	supervisor:start_link({local, ?MODULE}, ?MODULE, {UsersOpts, TwbsOpts})
.

-doc "Stops the tree, the server and users_api with it; `{error, not_running}` when it isn't running.".
-spec stop() -> ok | {error, not_running}.
stop()
->
	case whereis(?MODULE) of
		undefined -> {error, not_running};
		_Pid -> gen_server:stop(?MODULE)
	end
.

%% ---------------------------------------------------------------------
%% supervisor callback
%% ---------------------------------------------------------------------

-doc false.
-spec init({users_api:options(), twbs:options()}) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init({UsersOpts, TwbsOpts})
->
	Flags = #{strategy => one_for_one, intensity => 5, period => 10},
	Children = [
		#{id => users_api, start => {users_api, start_link, [UsersOpts]}, restart => transient},
		%% Time for twbs to let requests in progress finish (limits.drain_timeout).
		#{id => twbs, start => {twbs, start_link, [TwbsOpts]}, restart => transient, shutdown => 15000}],
	{ok, {Flags, Children}}
.
