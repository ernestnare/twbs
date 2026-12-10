-module(twbs_openapi).

-moduledoc """
/openapi.json and /docs: the OpenAPI description built from the
routed handlers, and Swagger UI for it.
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([builtin/2, serve_builtin/4]).

-include("../include/twbs.hrl").

%% The script on /docs that starts Swagger UI.
-define(SWAGGER_START, "SwaggerUIBundle({url: \"/openapi.json\", dom_id: \"#ui\"});").

%% ---------------------------------------------------------------------
%% OpenAPI: /openapi.json and /docs come before routes and static files
%% ---------------------------------------------------------------------

-doc """
These come before routes, so a handler routed at one of them is never
reached while it is on. /healthz comes before the rate limit and auth;
the others come after auth, so an auth prefix covers them too.
""".
builtin([<<"healthz">>], #{health := true}) -> {ok, health};
builtin([<<"metrics">>], #{metrics := true}) -> {ok, metrics};
builtin([<<"openapi.json">>], #{openapi := Info}) when Info =/= false -> {ok, spec};
builtin([<<"docs">>], #{openapi := Info}) when Info =/= false -> {ok, docs};
builtin(_Segments, _Ctx) -> none.

serve_builtin(Method, Page, Ctx, _Fmt) when Method =:= 'GET'; Method =:= 'HEAD' -> builtin_page(Page, Ctx);
serve_builtin(Method, _Page, _Ctx, Fmt) -> twbs_static:method_not_allowed(Method, Fmt).

builtin_page(health, _Ctx) -> {200, [{"Content-Type", "text/plain"}, {"Cache-Control", "no-store"}], <<"ok\n">>};
builtin_page(metrics, _Ctx)
->
	Open = case ets:info(?CONNS, size) of
		Size when is_integer(Size) -> Size;
		undefined -> 0
	end,
	Type = "text/plain; version=0.0.4; charset=utf-8",
	{200, [{"Content-Type", Type}, {"Cache-Control", "no-store"}], iolist_to_binary(twbs_metrics:render(Open))}
;
builtin_page(spec, Ctx = #{openapi := Info, auth := Auth})
->
	Spec = openapi_spec(Info, Auth, maps:get(host, Ctx, default)),
	{200, [{"Content-Type", "application/json"}], iolist_to_binary(json:encode(Spec))}
;
builtin_page(docs, #{openapi := Info, security_headers := On})
->
	Headers = [{"Content-Type", "text/html; charset=utf-8"}, {"Content-Security-Policy", docs_policy(On)}],
	{200, Headers, docs_page(Info)}
.

%% Built from the routes on every request, so it always matches what is
%% routed right now. Paths under an auth prefix are marked as needing a
%% bearer token, which gives Swagger UI its Authorize button.
openapi_spec(Info, Auth, Host)
->
	Routes = lists:sort(twbs_router:route_list(Host)),
	Parts = [Part || {Key, Module} <- Routes, {ok, Part} <- [handler_openapi(Key, Module)]],
	{Paths, Components} = lists:foldl(fun merge_part/2, {#{}, #{}}, Parts),
	Spec = #{openapi => <<"3.1.0">>, info => Info, paths => secure_paths(Paths, Auth), components => Components},
	case Auth of
		[] -> Spec;
		_ -> Spec#{components := merge_components(Components, #{securitySchemes => ?BEARER_SCHEME})}
	end
.

secure_paths(Paths, []) -> Paths;
secure_paths(Paths, Auth)
->
	maps:from_list([{Path, secure_item(Path, Item, Auth)} || {Path, Item} <- maps:to_list(Paths)])
.

secure_item(Path, Item, Auth) when is_map(Item)
->
	case twbs_auth:authorized(segments(Path), [], Auth) of
		open -> Item;
		_Protected -> maps:from_list([secure_operation(Key, Value) || {Key, Value} <- maps:to_list(Item)])
	end
;
secure_item(_Path, Item, _Auth) -> Item.

secure_operation(Key, Operation) when is_map(Operation)
->
	case lists:member(string:lowercase(unicode:characters_to_binary(atom_or_text(Key))), ?HTTP_METHODS) of
		true -> {Key, Operation#{security => [#{bearerAuth => []}]}};
		false -> {Key, Operation}
	end
;
secure_operation(Key, Value) -> {Key, Value}.

atom_or_text(Key) when is_atom(Key) -> atom_to_binary(Key);
atom_or_text(Key) -> Key.

segments(Path) -> [Seg || Seg <- binary:split(Path, <<"/">>, [global]), Seg =/= <<>>].

merge_part({Paths, Components}, {AllPaths, AllComponents})
->
	{maps:merge(AllPaths, Paths), merge_components(AllComponents, Components)}
.

%% A handler without openapi/0 is left out; one whose openapi/0 crashes is
%% left out and logged, so a mistake there can't break the whole spec.
handler_openapi(Key, Module)
->
	case erlang:function_exported(Module, openapi, 0) of
		false -> none;
		true
		->
			try
				{ok, prefix_paths(twbs_router:openapi_path(Key), Module:openapi())}
			catch
				Class:Reason
				->
					logger:error("twbs: ~p:openapi/0 failed: ~p:~p", [Module, Class, Reason], ?LOG),
					none
			end
	end
.

prefix_paths(Prefix, Doc) when is_map(Doc)
->
	Relative = maps:to_list(maps:get(paths, Doc, #{})),
	Paths = maps:from_list([{full_path(Prefix, Path), Item} || {Path, Item} <- Relative]),
	{Paths, maps:get(components, Doc, #{})}
;
prefix_paths(_Prefix, Doc) -> error({bad_openapi, Doc}).

%% "/api/users" + "/" -> "/api/users", "/api/users" + "/{id}" -> "/api/users/{id}"
full_path(Prefix, Path)
->
	case {Prefix, unicode:characters_to_binary(Path)} of
		{<<"/">>, Relative} -> Relative;
		{_, <<"/">>} -> Prefix;
		{_, Relative = <<"/", _/binary>>} -> <<Prefix/binary, Relative/binary>>;
		{_, Relative} -> <<Prefix/binary, "/", Relative/binary>>
	end
.

%% components is a map of maps (schemas, responses, ...): merge each kind.
merge_components(A, B) -> maps:merge_with(fun merge_kind/3, A, B).

merge_kind(_Kind, A, B) -> maps:merge(A, B).

%% /docs has a policy of its own, as one for the site (the csp option) would
%% rarely allow Swagger UI: only the script from the CDN and the one that
%% starts it may run.
docs_policy(On)
->
	Hash = base64:encode(crypto:hash(sha256, ?SWAGGER_START)),
	Scripts = ["script-src ", ?SWAGGER_UI, "/swagger-ui-bundle.js 'sha256-", Hash, "'"],
	iolist_to_binary([Scripts, "; object-src 'none'; base-uri 'none'", [["; ", ?NO_FRAMING] || On]])
.

docs_page(#{title := Title})
->
	iolist_to_binary([
		"<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n",
		"<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n",
		"<title>", html_escape(Title), "</title>\n",
		"<link rel=\"stylesheet\" href=\"", ?SWAGGER_UI, "/swagger-ui.css\"",
		" integrity=\"", ?SWAGGER_CSS_HASH, "\" crossorigin=\"anonymous\">\n",
		"</head>\n<body>\n<div id=\"ui\"></div>\n",
		"<script src=\"", ?SWAGGER_UI, "/swagger-ui-bundle.js\"",
		" integrity=\"", ?SWAGGER_JS_HASH, "\" crossorigin=\"anonymous\"></script>\n",
		"<script>", ?SWAGGER_START, "</script>\n",
		"</body>\n</html>\n"])
.

html_escape(Bin) -> << <<(html_char(C))/binary>> || <<C>> <= Bin >>.

html_char($<) -> <<"&lt;">>;
html_char($>) -> <<"&gt;">>;
html_char($&) -> <<"&amp;">>;
html_char($") -> <<"&quot;">>;
html_char(C) -> <<C>>.
