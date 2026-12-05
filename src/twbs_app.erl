-module(twbs_app).

-moduledoc """
OTP application for twbs: starts twbs_sup (users_api + the server)
with the options found in the twbs application environment.

```erlang
application:ensure_all_started(twbs).
application:stop(twbs).
```

Defaults are in src/twbs.app.src. Override them with a config file
(erl -config config/sys), on the command line (erl -twbs port 8099), or
with `application:set_env(twbs, port, 8099)` before starting. The keys
are the twbs options (all of them, see `twbs`) and
users_file.
""".

-behaviour(application).

-export([start/2, stop/1, reload/0]).

%% For the tests.
-export([anchor_paths/2]).

-define(KEYS, [
	port, docroot, https, redirect, routes, openapi, validate, max_connections,
	ip, auth, cors, access_log, limits, security_headers, hsts, trusted_proxies,
	rate_limit, compress, health, metrics, validate_responses, upload_dir, acceptors, middleware,
	secret, session, csrf, log_format, cache_control, hosts, users_file]).

-doc false.
-spec start(application:start_type(), term()) -> {ok, pid()} | {error, term()}.
start(_Type, _Args) -> twbs_sup:start_link(config()).

-doc false.
-spec stop(term()) -> ok.
stop(_State) -> ok.

-doc """
Applies the application environment as it is now to the running
server (`twbs:reconfigure/1`), e.g. after a release upgrade changed
sys.config or after `application:set_env/3`. users_file needs a restart.
""".
-spec reload() -> ok | {error, term()}.
reload() -> twbs:reconfigure(maps:remove(users_file, config())).

%% Only the keys that are set, so twbs keeps its own defaults for the rest.
config()
->
	Env = maps:from_list([{Key, Value} || Key <- ?KEYS, {ok, Value} <- [application:get_env(twbs, Key)]]),
	case release_root() of
		none -> Env;
		Root -> anchor_paths(Env, Root)
	end
.

%% Run from a release, relative file names in the environment are taken
%% from the release's root folder, not from the folder the node happened
%% to start in: a Windows service starts in ERTS's bin folder, which is
%% no place for data or logs (and read-only for LocalService). Run from
%% the project (rebar3 shell), they stay relative to the folder the node
%% was started in.
release_root()
->
	Root = code:root_dir(),
	case filelib:is_regular(filename:join([Root, "releases", "start_erl.data"])) of
		true -> Root;
		false -> none
	end
.

-doc false.
-spec anchor_paths(map(), file:filename_all()) -> map().
anchor_paths(Env, Root) -> maps:from_list([{Key, anchor(Key, Value, Root)} || {Key, Value} <- maps:to_list(Env)]).

anchor(Key, Path, Root) when Key =:= docroot; Key =:= access_log; Key =:= users_file; Key =:= upload_dir
->
	absolute(Path, Root)
;
anchor(https, Https, Root) when is_map(Https)
->
	Keys = [Key || Key <- [certfile, keyfile, cacertfile], maps:is_key(Key, Https)],
	Files = [{Key, absolute(maps:get(Key, Https), Root)} || Key <- Keys],
	maps:merge(Https, maps:from_list(Files))
;
anchor(auth, Auth, Root) when is_list(Auth) -> [anchor_auth(Entry, Root) || Entry <- Auth];
anchor(hosts, Hosts, Root) when is_map(Hosts)
->
	maps:from_list([anchor_host(Host, Root) || Host <- maps:to_list(Hosts)])
;
anchor(_Key, Value, _Root) -> Value.

%% {file, Path} token sources, alone or in a list.
anchor_auth({Prefix, Sources}, Root) when is_list(Sources)
->
	{Prefix, [anchor_tokens(Source, Root) || Source <- Sources]}
;
anchor_auth({Prefix, Source}, Root) -> {Prefix, anchor_tokens(Source, Root)};
anchor_auth(Entry, _Root) -> Entry.

anchor_tokens({file, Path}, Root) -> {file, absolute(Path, Root)};
anchor_tokens(Source, _Root) -> Source.

%% A virtual host's docroot and auth.
anchor_host({Host, Settings}, Root) when is_map(Settings) -> {Host, anchor_paths(Settings, Root)};
anchor_host(Host, _Root) -> Host.

%% A relative file name joined to Root; anything else (an absolute name,
%% or false for no access log) as it is.
absolute(Path, Root) when is_list(Path); is_binary(Path)
->
	case filename:pathtype(Path) of
		relative -> filename:join(Root, Path);
		_ -> Path
	end
;
absolute(Value, _Root) -> Value.
