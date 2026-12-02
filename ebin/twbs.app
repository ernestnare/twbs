%% Application resource file for twbs.
%%
%% The Emakefile compiles src/ into ebin/ but does not create this file,
%% so it lives here by hand. Keep it if you clear out ebin/.
%%
%% env holds the default twbs options (see twbs.erl). docroot is left out
%% so twbs uses <project>/www, and users_file so users_api uses
%% <project>/data/users.dets.
%%
%% /api needs a bearer token. The tokens come from the TWBS_API_TOKENS
%% environment variable (comma-separated); without it, every /api request
%% gets 401.

{application, twbs,
 [{description, "twbs: a small HTTP/HTTPS server with static files and handler modules"},
  {vsn, "0.3.0"},
  {modules, [twbs, twbs_app, twbs_sup, twbs_validate, twbs_ws, twbs_multipart, twbs_metrics, twbs_text,
             twbs_demo, users_api]},
  {registered, [twbs, twbs_sup, users_api]},
  %% crypto hashes the API tokens. ssl is only needed for HTTPS: started
  %% when it is installed, but the app also runs without it.
  {applications, [kernel, stdlib, crypto, ssl]},
  {optional_applications, [ssl]},
  {mod, {twbs_app, []}},
  {env, [{port, 8080},
         {ip, loopback},
         {redirect, false},
         {routes, [{"/api/users", users_api}, {"/demo", twbs_demo}]},
         {auth, [{"/api", {env, "TWBS_API_TOKENS"}}]},
         {access_log, "log/access.log"}]}
 ]}.
