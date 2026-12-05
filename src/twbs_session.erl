-module(twbs_session).

-moduledoc """
Sessions kept in a signed cookie: nothing is stored on the server, so
they survive restarts and work across several servers that share the
secret. Turned on with the secret and session options:

```erlang
twbs:start(#{secret => {env, "TWBS_SECRET"}, session => #{max_age => 86400}}).
```

In a handler:

```erlang
Session = twbs_session:get(Req),                    % #{} when there is none
Response = {200, Headers, Body},
twbs_session:put(Req, Session#{<<"user">> => 42}, Response)
twbs_session:clear(Req, Response)                   % log out
```

The data is a map that `json:encode/1` can write, and comes back the way
`json:decode/1` reads it: binary keys and text. Anyone holding the cookie
can read it (it is signed, not encrypted), so keep secrets out of it;
they can't change it, as a changed cookie no longer matches its
HMAC-SHA256 signature and counts as no session. A cookie holds about 4
KB, which `put/3` checks.

## Options (session => #{...})

```text
cookie    => auto       __Host-twbs_session over HTTPS (browsers then take
                         it only from this very host, over HTTPS), else
                         twbs_session; or a name of your own
max_age   => 604800     seconds the session lasts after each put/3
secure    => auto       true over HTTPS (auto), or always true / false
same_site => lax        lax | strict | none
path      => "/"
```
""".

-behaviour(twbs_middleware).

-export([get/1, put/3, clear/2]).

%% For twbs: the middleware hook, set-up, and signing for twbs_csrf.
-export([request/2, configure/2, forget/0, sign/1, verify/1]).

-export_type([options/0]).

-type options() :: #{
	cookie => auto | iodata(),
	max_age => pos_integer(),
	secure => auto | boolean(),
	same_site => lax | strict | none,
	path => iodata()}.

-define(SECRET, {twbs, secret}).
-define(CONFIG, {?MODULE, config}).
-define(DEFAULTS, #{
	cookie => auto,
	max_age => 604800,
	secure => auto,
	same_site => lax,
	path => <<"/">>}).
-define(MAX_COOKIE, 4000).

%% ---------------------------------------------------------------------
%% For handlers
%% ---------------------------------------------------------------------

-doc "The request's session data; `#{}` when it has none.".
-spec get(twbs:request()) -> map().
get(Req) -> maps:get(session, Req, #{}).

-doc "Response with the session set to Data, for max_age seconds from now.".
-spec put(twbs:request(), map(), twbs:response()) -> twbs:response().
put(Req, Data, {Status, Headers, Body}) when is_map(Data)
->
	Config = #{max_age := Age} = config(),
	Name = cookie_name(Req, Config),
	Expires = erlang:system_time(second) + Age,
	Value = sign(base64url(iolist_to_binary(json:encode(#{d => Data, e => Expires})))),
	case byte_size(Value) > ?MAX_COOKIE of
		true -> error({session_too_large, byte_size(Value)});
		false -> {Status, [twbs_cookie:set(Name, Value, cookie_options(Req, Config)) | Headers], Body}
	end
.

-doc "Response with the session cookie removed, to log out.".
-spec clear(twbs:request(), twbs:response()) -> twbs:response().
clear(Req, {Status, Headers, Body})
->
	Config = config(),
	Name = cookie_name(Req, Config),
	{Status, [twbs_cookie:delete(Name, cookie_options(Req, Config)) | Headers], Body}
.

%% ---------------------------------------------------------------------
%% For twbs
%% ---------------------------------------------------------------------

-doc "The middleware step: the session cookie, checked, as Req's session.".
-spec request(twbs:request(), term()) -> {continue, twbs:request()}.
request(Req, _Opts) -> {continue, Req#{session => read(Req)}}.

-doc """
Called by twbs at start. The secret is kept here, out of the options
and the connections' state, so it never shows up in a crash report.
""".
-spec configure(binary() | undefined, options() | false) -> ok.
configure(undefined, _Session) -> forget();
configure(Secret, Session)
->
	persistent_term:put(?SECRET, Secret),
	Config = case Session of
		false -> ?DEFAULTS;
		_ -> maps:merge(?DEFAULTS, maps:map(fun as_binary/2, Session))
	end,
	persistent_term:put(?CONFIG, Config)
.

-doc "Drops the secret and settings that `configure/2` kept.".
-spec forget() -> ok.
forget()
->
	_ = persistent_term:erase(?SECRET),
	_ = persistent_term:erase(?CONFIG),
	ok
.

-doc "Payload.Signature, where Payload must be base64url (it has no dots).".
-spec sign(binary()) -> binary().
sign(Payload) -> <<Payload/binary, ".", (mac(Payload))/binary>>.

-doc """
{ok, Payload} when Value is a Payload.Signature that `sign/1` made with
this secret; error otherwise.
""".
-spec verify(binary() | undefined) -> {ok, binary()} | error.
verify(Value) when is_binary(Value)
->
	case binary:split(Value, <<".">>) of
		[Payload, Mac] -> check_mac(Payload, Mac);
		_ -> error
	end
;
verify(_Value) -> error.

%% ---------------------------------------------------------------------

read(Req)
->
	Name = cookie_name(Req, config()),
	case verify(twbs_cookie:get(Name, Req)) of
		{ok, Payload} -> decode(Payload);
		error -> #{}
	end
.

%% Expired, or not what put/3 writes: no session.
decode(Payload)
->
	Now = erlang:system_time(second),
	try json:decode(base64:decode(Payload, #{mode => urlsafe, padding => false})) of
		#{<<"d">> := Data, <<"e">> := Expires} when is_map(Data), is_integer(Expires), Expires > Now -> Data;
		_ -> #{}
	catch
		_:_ -> #{}
	end
.

%% Constant time, so the signature can't be guessed byte by byte.
check_mac(Payload, Mac)
->
	Expected = mac(Payload),
	case byte_size(Mac) =:= byte_size(Expected) andalso crypto:hash_equals(Mac, Expected) of
		true -> {ok, Payload};
		false -> error
	end
.

mac(Payload) -> base64url(crypto:mac(hmac, sha256, secret(), Payload)).

secret()
->
	case persistent_term:get(?SECRET, undefined) of
		undefined -> error(no_secret);
		Secret -> Secret
	end
.

config() -> persistent_term:get(?CONFIG, ?DEFAULTS).

cookie_options(Req, #{max_age := Age, same_site := SameSite, path := Path, secure := Secure})
->
	#{max_age => Age, same_site => SameSite, path => Path, secure => secure(Secure, Req)}
.

%% __Host- cookies must be Secure, with Path=/ and no Domain.
cookie_name(Req, #{cookie := auto, path := <<"/">>, secure := Secure})
->
	case secure(Secure, Req) of
		true -> <<"__Host-twbs_session">>;
		false -> <<"twbs_session">>
	end
;
cookie_name(_Req, #{cookie := auto}) -> <<"twbs_session">>;
cookie_name(_Req, #{cookie := Name}) -> Name.

secure(auto, Req) -> maps:get(scheme, Req, http) =:= https;
secure(Secure, _Req) -> Secure.

base64url(Bytes) -> base64:encode(Bytes, #{mode => urlsafe, padding => false}).

as_binary(cookie, auto) -> auto;
as_binary(Key, Value) when Key =:= cookie; Key =:= path -> iolist_to_binary(Value);
as_binary(_Key, Value) -> Value.
