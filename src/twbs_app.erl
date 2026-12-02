-module(twbs_app).

%% OTP application for twbs: starts twbs_sup (users_api + the server)
%% with the options found in the twbs application environment.
%%
%%   application:ensure_all_started(twbs).
%%   application:stop(twbs).
%%
%% Defaults are in ebin/twbs.app. Override them with a config file
%% (erl -config config/sys), on the command line (erl -twbs port 8099), or
%% with application:set_env(twbs, port, 8099) before starting. The keys
%% are the twbs options (all of them, see ?KEYS below and twbs.erl) and
%% users_file.

-behaviour(application).

-export([start/2, stop/1]).

-define(KEYS, [
	port, docroot, https, redirect, routes, openapi, validate, max_connections,
	ip, auth, cors, access_log, limits, security_headers, hsts, trusted_proxies,
	rate_limit, compress, health, metrics, validate_responses, upload_dir, users_file]).

-spec start(application:start_type(), term()) -> {ok, pid()} | {error, term()}.
start(_Type, _Args) -> twbs_sup:start_link(config()).

-spec stop(term()) -> ok.
stop(_State) -> ok.

%% Only the keys that are set, so twbs keeps its own defaults for the rest.
config()
->
	maps:from_list([{Key, Value} || Key <- ?KEYS, {ok, Value} <- [application:get_env(twbs, Key)]])
.
