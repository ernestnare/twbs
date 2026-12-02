-module(twbs_test_ws).

%% A WebSocket callback for the tests: greets, echoes every frame, stops
%% on "stop", crashes on "crash", and passes {say, Text} messages from
%% other processes on to the client.

-behaviour(twbs_ws).

-export([init/1, handle_frame/2, handle_info/2, terminate/2]).

init(Arg)
->
	_ = (catch register(?MODULE, self())),
	{reply, {text, <<"hello">>}, Arg}
.

handle_frame({text, <<"stop">>}, State) -> {stop, State};
handle_frame({text, <<"crash">>}, _State) -> error(ws_boom);
handle_frame(Frame, State) -> {reply, Frame, State}.

handle_info({say, Text}, State) -> {reply, [{text, Text}, {binary, Text}], State};
handle_info(_Message, State) -> {ok, State}.

terminate(Reason, _State)
->
	case whereis(twbs_test_ws_watcher) of
		undefined -> ok;
		Pid -> Pid ! {ws_terminated, Reason}
	end
.
