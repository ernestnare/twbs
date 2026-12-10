-module(twbs_acceptor).

-moduledoc """
Acceptors: a pool per listen socket (the acceptors option), each
accepting connections and handing every one to a process of its own
(twbs_conn).
Part of twbs, not for use on its own; see `twbs`.
""".

%% For twbs's other modules.
-export([start_acceptor/3]).

%% Started or called through ?MODULE, so that running processes move on to
%% newly loaded code.
-export([accept_loop/3, refused/1]).

-include("../include/twbs.hrl").

-doc "Key names the listener's context in persistent_term (see twbs_conn).".
start_acceptor(Scheme, LSock, Key) -> spawn_link(?MODULE, accept_loop, [Scheme, LSock, Key]).

accept_loop(Scheme, LSock, Key)
->
	case twbs_conn:accept(Scheme, LSock) of
		{ok, Conn}
		->
			_ = hand_off(Conn, Key),
			?MODULE:accept_loop(Scheme, LSock, Key);
		{error, closed} -> ok;
		{error, Reason}
		->
			logger:error("twbs: accept failed: ~p", [Reason], ?LOG),
			timer:sleep(100),
			?MODULE:accept_loop(Scheme, LSock, Key)
	end
.

%% The context is read for each connection, so twbs:reconfigure/1 reaches
%% the next one.
hand_off(Conn, Key)
->
	case twbs_conn:context(Key) of
		undefined -> close(Conn);
		Ctx -> hand_off(Conn, Key, Ctx)
	end
.

close({Transport, Sock}) -> Transport:close(Sock).

hand_off(Conn, Key, Ctx = #{max_connections := Max, limits := #{max_client_connections := PerClient}})
->
	Client = connection_client(Conn, maps:get(trusted_proxies, Ctx)),
	case {room(Max), client_room(Client, PerClient)} of
		{true, true} -> start_connection(Conn, Key, Client);
		{false, _} -> refuse(Conn, max_connections);
		{true, false} -> refuse(Conn, max_client_connections)
	end
.

%% Who the connection counts against: its address (an IPv6 /64), or
%% nobody for a trusted proxy, whose connections carry many clients.
connection_client(Conn, Proxies)
->
	case twbs_conn:peer_ip(twbs_conn:peer(Conn)) of
		undefined -> nobody;
		Ip
		->
			case twbs_conn:trusted(Ip, Proxies) of
				true -> nobody;
				false -> twbs_limits:rate_key(Ip)
			end
	end
.

%% Is there room for one more? A connection killed outright (by a code
%% purge, say) never takes itself off the list, so before saying no, drop
%% the ones that are gone.
room(Max)
->
	case ets:info(?CONNS, size) of
		Count when is_integer(Count), Count < Max -> true;
		Count when is_integer(Count)
		->
			drop_dead(),
			ets:info(?CONNS, size) < Max;
		undefined -> false
	end
.

client_room(nobody, _Max) -> true;
client_room(Client, Max)
->
	case client_count(Client) < Max of
		true -> true;
		false
		->
			drop_dead(),
			client_count(Client) < Max
	end
.

client_count(Client) -> ets:select_count(?CONNS, [{{'_', '_', Client}, [], [true]}]).

drop_dead() -> _ = [ets:delete(?CONNS, Pid) || {Pid, _, _} <- ets:tab2list(?CONNS), not is_process_alive(Pid)], ok.

%% A connection is new, with the time it came, until its first request:
%% stopping waits a moment for that request, which is likely on its way.
start_connection(Conn, Key, Client)
->
	Pid = spawn(twbs_conn, connection, [Conn, Key]),
	ets:insert(?CONNS, {Pid, {new, erlang:monotonic_time(millisecond)}, Client}),
	case give(Conn, Pid) of
		ok -> ok;
		error -> ets:delete(?CONNS, Pid)
	end
.

%% Over the limit, a plain HTTP client gets a short 503, sent from a
%% process of its own so the acceptor doesn't wait on it; a TLS client is
%% just closed, since answering would take a whole handshake first.
refuse(Conn, Reason)
->
	twbs_events:execute([twbs, connection, refused], #{}, #{reason => Reason}),
	refuse(Conn)
.

refuse(Conn = {gen_tcp, _Sock}) -> give(Conn, spawn(?MODULE, refused, [Conn]));
refuse({ssl, Sock}) -> ssl:close(Sock).

refused(Conn = {gen_tcp, Sock})
->
	receive
		{go, Sock} -> ok
	end,
	Response = [
		"HTTP/1.1 503 Service Unavailable\r\n",
		"Date: ", twbs_http:http_date(), "\r\n",
		"Retry-After: 1\r\n",
		"Content-Length: 0\r\n",
		"Connection: close\r\n\r\n"],
	twbs_conn:sock_send(Conn, Response),
	twbs_conn:linger_close(Conn)
.

%% Make Pid the socket's owner and tell it to start. error if the client
%% has already gone.
give({Transport, Sock}, Pid)
->
	case Transport:controlling_process(Sock, Pid) of
		ok
		->
			Pid ! {go, Sock},
			ok;
		{error, _}
		->
			exit(Pid, kill),
			Transport:close(Sock),
			error
	end
.
