-module(users_api).

-moduledoc """
Example REST API for twbs: users kept in a DETS file, so they survive
restarts and crashes.

```erlang
twbs:start().
users_api:start().                                   % data/users.dets
users_api:start(#{file => "C:/data/users.dets"}).    % somewhere else
twbs:add_route("/api/users", users_api).
```

```text
GET    /api/users        list users, ?limit=&offset=     200 + X-Total-Count, Link
POST   /api/users        create {"name": .., "email": ..} 201 + Location
GET    /api/users/Id     one user                        200 / 404
PUT    /api/users/Id     replace (name required)         200 / 404
PATCH  /api/users/Id     change some fields              200 / 404
DELETE /api/users/Id     delete                          204 / 404
```

Bodies must be JSON (Content-Type: application/json): 415 otherwise,
400 if the JSON doesn't parse, 422 if the fields are wrong (a name
longer than 100 characters too), 409 for an email another user already
has (in any case). Every response, errors included, is JSON.

`openapi/0` describes all of this for twbs's /openapi.json and /docs.

The file is opened by a small gen_server started by `start/0,1` (or
`start_link/0,1` from a supervisor, see twbs_sup); connection processes
that run `handle/1` read and write it through DETS. Writes reach the disk
within a second (auto_save), and a file that wasn't closed cleanly is
repaired the next time it is opened. `terminate/2` closes it on stop and
on a supervisor's shutdown.
""".

-behaviour(gen_server).

-export([start/0, start/1, start_link/0, start_link/1, stop/0, handle/1, openapi/0]).

-export([init/1, handle_call/3, handle_cast/2, terminate/2]).

-type options() :: #{file => file:filename_all()}.
-export_type([options/0]).

-define(TABLE, ?MODULE).
-define(AUTO_SAVE, 1000).
-define(MAX_PAGE, 1000).
-define(MAX_NAME, 100).              % characters
-define(MAX_EMAIL, 254).             % characters, the most an address can have
%% Something@something.something, without spaces: enough to catch mistakes.
-define(EMAIL, "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$").

%% ---------------------------------------------------------------------
%% Store process
%% ---------------------------------------------------------------------

-doc "Opens the store in data/users.dets, not linked to the caller.".
-spec start() -> {ok, pid()} | {error, term()}.
start() -> start(#{}).

-doc """
Opens the store in the file `#{file => Path}` names, not linked to the
caller; `{error, already_running}` while it runs.
""".
-spec start(options()) -> {ok, pid()} | {error, term()}.
start(Opts) -> started(gen_server:start({local, ?MODULE}, ?MODULE, Opts, [])).

-doc "As `start/0`, but linked to the caller, for a supervisor.".
-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() -> start_link(#{}).

-doc "As `start/1`, but linked to the caller, for a supervisor.".
-spec start_link(options()) -> {ok, pid()} | {error, term()}.
start_link(Opts) -> started(gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, [])).

started({error, {already_started, _Pid}}) -> {error, already_running};
started(Result) -> Result.

-doc "Closes the store; `{error, not_running}` when it isn't open.".
-spec stop() -> ok | {error, not_running}.
stop()
->
	try
		gen_server:stop(?MODULE)
	catch
		exit:noproc -> {error, not_running}
	end
.

%% {error, Reason} makes start/1 return it and the process end normally.
-doc false.
-spec init(options()) -> {ok, atom()} | {error, term()}.
init(Opts)
->
	%% So a supervisor's shutdown reaches terminate/2 and the file gets closed.
	process_flag(trap_exit, true),
	File = unicode:characters_to_list(maps:get(file, Opts, default_file())),
	ok = filelib:ensure_dir(File),
	case dets:open_file(?TABLE, [{file, File}, {type, set}, {auto_save, ?AUTO_SAVE}]) of
		{ok, ?TABLE}
		->
			%% Only the first time: later starts keep counting from where they were.
			_ = dets:insert_new(?TABLE, {next_id, 0}),
			{ok, ?TABLE};
		{error, Reason} -> {error, {users_file, File, Reason}}
	end
.

%% The writes, one at a time; handle/1 reads the file directly. Being one
%% at a time is also what keeps two users from getting the same email.
-doc false.
handle_call({create, Fields}, _From, Table)
->
	case email_taken(Fields, none) of
		true -> {reply, email_taken, Table};
		false
		->
			Id = dets:update_counter(Table, next_id, 1),
			{reply, {ok, save(Id, Fields)}, Table}
	end
;
handle_call({replace, Id, Fields}, _From, Table)
->
	case {lookup(Id), email_taken(Fields, Id)} of
		{error, _} -> {reply, not_found, Table};
		{{ok, _Old}, true} -> {reply, email_taken, Table};
		{{ok, _Old}, false} -> {reply, {ok, save(Id, Fields)}, Table}
	end
;
handle_call({patch, Id, Fields}, _From, Table)
->
	case lookup(Id) of
		{ok, Old}
		->
			New = maps:merge(Old, Fields),
			case email_taken(New, Id) of
				true -> {reply, email_taken, Table};
				false -> {reply, {ok, save(Id, New)}, Table}
			end;
		error -> {reply, not_found, Table}
	end
;
handle_call({delete, Id}, _From, Table)
->
	case lookup(Id) of
		{ok, _User} -> {reply, dets:delete(Table, Id), Table};
		error -> {reply, not_found, Table}
	end
;
handle_call(_Request, _From, Table) -> {reply, {error, unknown_request}, Table}.

-doc false.
handle_cast(_Request, Table) -> {noreply, Table}.

-doc false.
terminate(_Reason, Table)
->
	_ = dets:close(Table),
	ok
.

%% <project>/data/users.dets, found from where this module was loaded.
default_file()
->
	case code:which(?MODULE) of
		Beam when is_list(Beam)
		->
			ProjectDir = filename:dirname(filename:dirname(filename:absname(Beam))),
			filename:join([ProjectDir, "data", "users.dets"]);
		_ -> filename:absname("data/users.dets")
	end
.

%% ---------------------------------------------------------------------
%% Requests
%% ---------------------------------------------------------------------

-doc "The handler: answers the requests listed above.".
-spec handle(twbs:request()) -> twbs:response().
handle(Req = #{path_info := PathInfo})
->
	case dets:info(?TABLE) of
		undefined -> error_json(503, <<"user store is not running; call users_api:start()">>);
		_ -> route(Req, PathInfo)
	end
.

route(Req = #{method := 'GET'}, []) -> list(Req);
route(Req = #{method := 'POST'}, []) -> create(Req);
route(#{method := 'OPTIONS'}, []) -> {204, [{"Allow", "GET, POST, OPTIONS"}], <<>>};
route(_Req, []) -> method_not_allowed("GET, POST, OPTIONS");
route(Req = #{method := Method}, [IdBin])
->
	case parse_id(IdBin) of
		{ok, Id} -> item(Method, Id, Req);
		error -> not_found()
	end
;
route(_Req, _PathInfo) -> not_found().

%% One page of users, oldest first: ?limit=N (1..1000, default 100) and
%% ?offset=M. X-Total-Count has the number of users, and Link the next
%% page when there is one.
list(Req = #{path := Path})
->
	{Limit, Offset} = page(Req),
	All = list_users(),
	Total = length(All),
	Users = lists:sublist(drop(Offset, All), Limit),
	Next = case Offset + Limit < Total of
		true -> [{"Link", io_lib:format("<~s?limit=~B&offset=~B>; rel=\"next\"", [Path, Limit, Offset + Limit])}];
		false -> []
	end,
	{200, [{"Content-Type", "application/json"}, {"X-Total-Count", integer_to_list(Total)} | Next], json:encode(Users)}
.

drop(N, List) when N >= length(List) -> [];
drop(N, List) -> lists:nthtail(N, List).

%% From the checked parameters when twbs validated the request, otherwise
%% from the query string; anything out of range falls back to the default.
page(Req)
->
	Limit = page_number(<<"limit">>, Req, 100),
	Offset = page_number(<<"offset">>, Req, 0),
	{clamp(Limit, 1, ?MAX_PAGE, 100), clamp(Offset, 0, infinity, 0)}
.

page_number(Name, Req, Default)
->
	case maps:find(Name, maps:get(params, Req, #{})) of
		{ok, Value} -> Value;
		error
		->
			case lists:keyfind(Name, 1, maps:get(query, Req, [])) of
				{_, Text} when is_binary(Text) -> parse_integer(Text, Default);
				_ -> Default
			end
	end
.

parse_integer(Text, Default)
->
	try binary_to_integer(Text) of
		N -> N
	catch
		error:badarg -> Default
	end
.

clamp(N, Min, infinity, _Default) when is_integer(N), N >= Min -> N;
clamp(N, Min, Max, _Default) when is_integer(N), N >= Min, N =< Max -> N;
clamp(_N, _Min, _Max, Default) -> Default.

create(Req = #{path := Path})
->
	case read_json(Req, full) of
		{ok, Fields}
		->
			case write({create, Fields}) of
				{ok, User = #{id := Id}}
				->
					Location = [trim_slashes(Path), "/", integer_to_binary(Id)],
					{201, [{"Content-Type", "application/json"}, {"Location", Location}], json:encode(User)};
				Other -> written(Other)
			end;
		{error, Status, Message} -> error_json(Status, Message)
	end
.

item('GET', Id, _Req)
->
	case lookup(Id) of
		{ok, User} -> json(200, User);
		error -> not_found()
	end
;
item('PUT', Id, Req) -> write_json(Req, full, {replace, Id});
item('PATCH', Id, Req) -> write_json(Req, partial, {patch, Id});
item('DELETE', Id, _Req) -> written(write({delete, Id}));
item('OPTIONS', _Id, _Req) -> {204, [{"Allow", "GET, PUT, PATCH, DELETE, OPTIONS"}], <<>>};
item(_Method, _Id, _Req) -> method_not_allowed("GET, PUT, PATCH, DELETE, OPTIONS").

write_json(Req, Mode, {Action, Id})
->
	case read_json(Req, Mode) of
		{ok, Fields} -> written(write({Action, Id, Fields}));
		{error, Status, Message} -> error_json(Status, Message)
	end
.

written({ok, User}) -> json(200, User);
written(ok) -> {204, [], <<>>};
written(not_found) -> not_found();
written(email_taken) -> error_json(409, <<"email is already in use">>);
written({error, unavailable}) -> error_json(503, <<"user store is not running; call users_api:start()">>).

%% ---------------------------------------------------------------------
%% Storage. Reads go straight to the file; every write goes through the
%% store process, one at a time, so two PATCHes to the same user can't
%% undo each other's changes.
%% ---------------------------------------------------------------------

write(Request)
->
	try
		gen_server:call(?MODULE, Request)
	catch
		exit:_ -> {error, unavailable}
	end
.

list_users()
->
	Rows = dets:select(?TABLE, [{{'$1', '$2'}, [{is_integer, '$1'}], [{{'$1', '$2'}}]}]),
	[User || {_Id, User} <- lists:keysort(1, Rows)]
.

lookup(Id)
->
	case dets:lookup(?TABLE, Id) of
		[{Id, User}] -> {ok, User};
		[] -> error
	end
.

%% A full write (POST, PUT) leaves out email when it wasn't given, so
%% default it to null; a PATCH merges into the old user first.
save(Id, Fields)
->
	User = maps:merge(#{email => null}, Fields#{id => Id}),
	ok = dets:insert(?TABLE, {Id, User}),
	User
.

%% Does a user other than Id have this email, in any case?
email_taken(#{email := Email}, Id) when is_binary(Email)
->
	Wanted = string:casefold(Email),
	Others = [Taken || #{id := Other, email := Taken} <- list_users(), Other =/= Id, is_binary(Taken)],
	lists:member(Wanted, [string:casefold(Taken) || Taken <- Others])
;
email_taken(_Fields, _Id) -> false.

parse_id(Bin)
->
	try binary_to_integer(Bin) of
		Id when Id > 0 -> {ok, Id};
		_ -> error
	catch
		error:badarg -> error
	end
.

%% ---------------------------------------------------------------------
%% JSON in and out
%% ---------------------------------------------------------------------

%% Mode is full (POST, PUT: name required) or partial (PATCH).
read_json(#{headers := Headers, body := Body}, Mode)
->
	case is_json(Headers) of
		false -> {error, 415, <<"Content-Type must be application/json">>};
		true
		->
			try json:decode(Body) of
				Json
				->
					case validate(Json, Mode) of
						{ok, Fields} -> {ok, Fields};
						{error, Message} -> {error, 422, Message}
					end
			catch
				error:_ -> {error, 400, <<"body is not valid JSON">>}
			end
	end
.

is_json(Headers)
->
	case lists:keyfind(<<"content-type">>, 1, Headers) of
		{_, Type} -> binary:match(twbs_text:lower(Type), <<"application/json">>) =/= nomatch;
		false -> false
	end
.

validate(Json, Mode) when is_map(Json)
->
	case maps:keys(maps:without([<<"name">>, <<"email">>], Json)) of
		[Field | _] when is_binary(Field) -> {error, <<"unknown field: ", Field/binary>>};
		[]
		->
			Name = maps:get(<<"name">>, Json, missing),
			Email = maps:get(<<"email">>, Json, missing),
			LongName = is_binary(Name) andalso length_over(Name, ?MAX_NAME),
			if
				Name =:= missing, Mode =:= full -> {error, <<"name is required">>};
				Name =/= missing, not is_binary(Name) -> {error, <<"name must be a string">>};
				Name =:= <<>> -> {error, <<"name must not be empty">>};
				LongName -> {error, <<"name must be at most 100 characters">>};
				Email =/= missing, Email =/= null, not is_binary(Email)
				->
					{error, <<"email must be a string or null">>};
				is_binary(Email) andalso Email =/= <<>> -> check_email(Name, Email);
				true -> {ok, fields(Name, Email)}
			end
	end
;
validate(_Json, _Mode) -> {error, <<"body must be a JSON object">>}.

%% The fields that were given, as the map that gets stored.
fields(Name, Email)
->
	maps:from_list([{Key, Value} || {Key, Value} <- [{name, Name}, {email, Email}], Value =/= missing])
.

check_email(Name, Email)
->
	case length_over(Email, ?MAX_EMAIL) orelse re:run(Email, ?EMAIL, [unicode, {capture, none}]) =:= nomatch of
		false -> {ok, fields(Name, Email)};
		true -> {error, <<"email must be an email address">>}
	end
.

%% In characters, not bytes; text that isn't UTF-8 counts as too long.
length_over(Text, Max)
->
	case unicode:characters_to_list(Text) of
		Chars when is_list(Chars) -> length(Chars) > Max;
		_ -> true
	end
.

json(Status, Term) -> {Status, [{"Content-Type", "application/json"}], json:encode(Term)}.

%% /api/users/ -> /api/users
trim_slashes(<<>>) -> <<>>;
trim_slashes(Path)
->
	case binary:last(Path) of
		$/ -> trim_slashes(binary:part(Path, 0, byte_size(Path) - 1));
		_ -> Path
	end
.

error_json(Status, Message) -> json(Status, #{error => Message}).

not_found() -> error_json(404, <<"not found">>).

method_not_allowed(Allow)
->
	{405, Headers, Body} = error_json(405, <<"method not allowed">>),
	{405, [{"Allow", Allow} | Headers], Body}
.

%% ---------------------------------------------------------------------
%% OpenAPI description for twbs's /openapi.json. Paths are relative to
%% wherever this module is routed: "/" is the collection, "/{id}" one user.
%% Text is in binaries; atoms such as string or users become JSON strings.
%% ---------------------------------------------------------------------

-doc "The description of the API, for /openapi.json.".
-spec openapi() -> map().
openapi()
->
	#{
		paths => #{
			<<"/">> => collection_paths(),
			<<"/{id}">> => user_paths()},
		components => #{schemas => schemas()}}
.

%% /api/users
collection_paths()
->
	#{
		get => operation(<<"List users">>, listUsers, #{
			parameters => [
				query_number(limit, #{minimum => 1, maximum => ?MAX_PAGE, default => 100}),
				query_number(offset, #{minimum => 0, default => 0})],
			responses => #{
				200 => page_response()}}),
		post => operation(<<"Create a user">>, createUser, #{
			requestBody => body('UserInput'),
			responses => #{
				201 => created_response(),
				400 => error_response(<<"The body is not valid JSON">>),
				409 => error_response(<<"Another user has this email">>),
				415 => error_response(<<"Content-Type is not application/json">>),
				422 => error_response(<<"A field is missing, unknown or of the wrong type">>)}})}
.

%% /api/users/{id}
user_paths()
->
	#{
		parameters => [#{name => id, in => path, required => true, schema => #{type => integer, minimum => 1}}],
		get => operation(<<"Get a user">>, getUser, #{
			responses => #{
				200 => response(<<"The user">>, ref('User')),
				404 => error_response(<<"No such user">>)}}),
		put => operation(<<"Replace a user">>, replaceUser, #{
			requestBody => body('UserInput'),
			responses => write_responses()}),
		patch => operation(<<"Change some fields of a user">>, updateUser, #{
			requestBody => body('UserPatch'),
			responses => write_responses()}),
		delete => operation(<<"Delete a user">>, deleteUser, #{
			responses => #{
				204 => #{description => <<"Deleted">>},
				404 => error_response(<<"No such user">>)}})}
.

schemas()
->
	#{
		'User' => #{
			type => object,
			required => [id, name, email],
			properties => #{id => #{type => integer}, name => name(), email => nullable_email()}},
		'UserInput' => #{
			type => object,
			required => [name],
			additionalProperties => false,
			properties => #{name => name(), email => nullable_email()}},
		'UserPatch' => #{
			type => object,
			additionalProperties => false,
			properties => #{name => name(), email => nullable_email()}},
		'Error' => #{
			type => object,
			required => [error],
			properties => #{error => #{type => string}}}}
.

operation(Summary, Id, Details)
->
	maps:merge(#{tags => [users], summary => Summary, operationId => Id}, Details)
.

write_responses()
->
	#{
		200 => response(<<"The user after the change">>, ref('User')),
		400 => error_response(<<"The body is not valid JSON">>),
		404 => error_response(<<"No such user">>),
		409 => error_response(<<"Another user has this email">>),
		415 => error_response(<<"Content-Type is not application/json">>),
		422 => error_response(<<"A field is missing, unknown or of the wrong type">>)}
.

created_response()
->
	Location = #{description => <<"URL of the new user">>, schema => #{type => string}},
	maps:put(headers, #{'Location' => Location}, response(<<"The new user">>, ref('User')))
.

page_response()
->
	Headers = #{
		'X-Total-Count' => header(<<"How many users there are">>, integer),
		'Link' => header(<<"The next page, when there is one: <...>; rel=\"next\"">>, string)},
	Users = #{type => array, items => ref('User')},
	maps:put(headers, Headers, response(<<"One page of users, oldest first">>, Users))
.

header(Description, Type) -> #{description => Description, schema => #{type => Type}}.

query_number(Name, Limits) -> #{name => Name, in => query, schema => Limits#{type => integer}}.

response(Description, Schema)
->
	#{description => Description, content => #{'application/json' => #{schema => Schema}}}
.

error_response(Description) -> response(Description, ref('Error')).

body(Schema) -> #{required => true, content => #{'application/json' => #{schema => ref(Schema)}}}.

ref(Schema) -> #{'$ref' => <<"#/components/schemas/", (atom_to_binary(Schema))/binary>>}.

%% OpenAPI 3.1: the string "null", not JSON null, in the type list. format
%% applies only when the value is a string.
nullable_email() -> #{type => [string, <<"null">>], format => email, maxLength => ?MAX_EMAIL}.

name() -> #{type => string, minLength => 1, maxLength => ?MAX_NAME}.
