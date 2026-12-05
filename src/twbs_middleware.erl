-module(twbs_middleware).

-moduledoc """
Middleware: your own steps in twbs's request pipeline, given with the
middleware option:

```erlang
twbs:start(#{middleware => [my_tracing, {my_auth, #{realm => "admin"}}]}).
```

A middleware module exports either or both of

```erlang
request(Req, Opts) -> {continue, Req} | {stop, Response}
response(Req, Response, Opts) -> Response
```

where Opts is the second element of {Module, Opts}, or [] for a bare
Module. Requests go through `request/2` in list order; answers come back
through `response/3` in reverse, like layers of an onion. A middleware
that stops a request answers it itself, and only those before it in the
list see that answer.

Where they run: after the rate limit, CORS preflight, /healthz,
/openapi.json and /docs, and before auth, so a middleware that changes
the path (Req#{path := ...}) is still subject to the auth prefixes for
the new path. Auth's 401s, routes, static files and /metrics all come
back through `response/3`.

They run in the connection's process, so they should be quick: a slow
one holds up its connection, and handler_timeout doesn't cover it. One
that crashes, or returns something else, gets the client a 500 and is
logged.

Example: a header on every answer.

```erlang
-module(powered_by).
-behaviour(twbs_middleware).
-export([response/3]).

response(_Req, {Status, Headers, Body}, _Opts) -> {Status, [{"X-Powered-By", "twbs"} | Headers], Body}.
```
""".

-doc """
Every request on its way in: `{continue, Req}` passes it on, changed
or not, and `{stop, Response}` answers it.
""".
-callback request(Req :: twbs:request(), Opts :: term()) -> {continue, twbs:request()} | {stop, twbs:response()}.
-doc "Every answer on its way out, returned changed or not.".
-callback response(Req :: twbs:request(), Response :: twbs:response(), Opts :: term()) -> twbs:response().
-optional_callbacks([request/2, response/3]).
