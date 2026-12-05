-module(twbs_demo).

-moduledoc """
Example dynamic handler for twbs.

```erlang
twbs:start().
twbs:add_route("/demo", twbs_demo).
```

```text
GET  /demo              form asking for your name
GET  /demo?name=Ada     greeting, name from the query string
POST /demo              greeting, name from the posted form
GET  /demo/hello/Ada    greeting, name from the path
GET  /demo/time         the server's time as JSON
```
""".

-export([handle/1]).

-doc "The handler: answers the requests listed above.".
-spec handle(twbs:request()) -> twbs:response().
handle(#{method := 'GET', path_info := [], query := Query})
->
	case value(<<"name">>, Query) of
		undefined -> page(form());
		Name -> page(greeting(Name))
	end
;
handle(#{method := 'POST', path_info := [], body := Body})
->
	Form = case uri_string:dissect_query(Body) of
		Pairs when is_list(Pairs) -> Pairs;
		_ -> []
	end,
	case value(<<"name">>, Form) of
		undefined -> page(form());
		Name -> page(greeting(Name))
	end
;
handle(#{method := 'GET', path_info := [<<"hello">>, Name]}) -> page(greeting(Name));
handle(#{method := 'GET', path_info := [<<"time">>]})
->
	{200, [{"Content-Type", "application/json"}], ["{\"utc\":\"", now_utc(), "\"}\n"]}
;
handle(_Req) -> {404, [{"Content-Type", "text/plain; charset=utf-8"}], <<"Not found\n">>}.

%% ---------------------------------------------------------------------

form()
->
	["<h1>Hello from Erlang</h1>\n",
	 "<form method=\"post\">\n",
	 "  <label>Your name <input name=\"name\" autofocus></label>\n",
	 "  <button>Greet me</button>\n",
	 "</form>\n"]
.

greeting(Name)
->
	["<h1>Hello, ", escape(Name), "!</h1>\n",
	 "<p>This page was made at ", now_utc(), " by process ", pid_to_list(self()), ".</p>\n",
	 "<p><a href=\"?\">Back</a></p>\n"]
.

page(Content)
->
	Head = [
		"<!DOCTYPE html>\n<html lang=\"en\">\n",
		"<head><meta charset=\"utf-8\"><title>twbs demo</title></head>\n<body>\n"],
	{200, [{"Content-Type", "text/html; charset=utf-8"}], [Head, Content, "</body>\n</html>\n"]}
.

value(Key, Pairs)
->
	case lists:keyfind(Key, 1, Pairs) of
		{_, Value} when is_binary(Value), Value =/= <<>> -> Value;
		_ -> undefined
	end
.

now_utc() -> calendar:system_time_to_rfc3339(erlang:system_time(second), [{offset, "Z"}]).

%% Anything that came from the request must be escaped before it goes
%% into HTML, or a visitor could inject their own markup and scripts.
escape(Bin) -> << <<(escape_char(C))/binary>> || <<C>> <= Bin >>.

escape_char($<) -> <<"&lt;">>;
escape_char($>) -> <<"&gt;">>;
escape_char($&) -> <<"&amp;">>;
escape_char($") -> <<"&quot;">>;
escape_char($') -> <<"&#39;">>;
escape_char(C) -> <<C>>.
