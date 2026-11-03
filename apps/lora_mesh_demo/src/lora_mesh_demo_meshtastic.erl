%% lora_mesh_demo_meshtastic -- "events on air" for Meshtastic.
%%
%% A few imaginary nodes (Alice's handheld, Bob's car, a weather
%% station) send packets now and then.  Each packet is heard by home,
%% hill, or both -- each board with its own signal strength and a small
%% random delay, just like real radios at two locations.  When both
%% hear it, the router merges the two copies into one.
%%
%% Try in the shell:
%%     lora_mesh_demo_meshtastic:say("Alice", "ping").
%%     lora_mesh_demo_meshtastic:say("Bob", "hello", [hill]).
%%     lora_mesh_demo_meshtastic:pause().   /  resume().
%%     lora_mesh_fake_board:power(hill, off).

-module(lora_mesh_demo_meshtastic).
-behaviour(gen_server).

-export([start_link/0,
         say/2,
         say/3,
         on_air/2,
         pause/0,
         resume/0,
         nodes/0]).

%% used by timer:apply_after/4
-export([deliver/3]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-define(MT, lora_mesh_meshtastic_codec).

%% An imaginary remote node.
-record(rnode,
        {num       :: integer(),
         long      :: binary(),
         short     :: binary(),
         lat       :: float(),
         lon       :: float(),
         battery   :: integer(),
         %% average RSSI at each board; missing = out of range
         signal    :: #{atom() => integer()}}).

-record(st,
        {boards  :: [atom()],
         rnodes  :: [#rnode{}],
         running = true :: boolean()}).

-define(TEXTS,
        [<<"ping">>,
         <<"ping">>,
         <<"hello from the trail">>,
         <<"anyone on channel 0?">>,
         <<"QSL, signal good here">>,
         <<"heading back now">>,
         <<"測試 中文訊息"/utf8>>]).

%%====================================================================
%% API
%%====================================================================

start_link() ->
    gen_server:start_link(
      {local, ?MODULE},
      ?MODULE,
      [],
      []).

%% Make a remote node say something (heard by its usual boards).
say(Who, Text) ->
    gen_server:call(?MODULE, {say, name(Who), text(Text), default}).

%% ... heard only by the given boards, e.g. [hill]
say(Who, Text, Boards) ->
    gen_server:call(?MODULE, {say, name(Who), text(Text), Boards}).

%% A board transmitted (the bridge sent mesh/tx).  The OTHER boards
%% hear it, as a packet from that board's own node.
on_air(FromBoard, MeshPacket) ->
    gen_server:cast(?MODULE, {on_air, FromBoard, MeshPacket}).

pause() ->
    gen_server:call(?MODULE, {running, false}).

resume() ->
    gen_server:call(?MODULE, {running, true}).

nodes() ->
    gen_server:call(?MODULE, nodes).

%%====================================================================
%% gen_server
%%====================================================================

init([]) ->
    Boards = [B || {B, _, _, _, _} <- env(meshtastic_boards, [])],
    St = #st{boards = Boards, rnodes = remote_nodes()},
    %% give the bridges a moment to connect, then everyone announces
    erlang:send_after(1500, self(), announce),
    erlang:send_after(next_ms(), self(), tick),
    {ok, St}.

handle_call({say, Who, Text, Boards}, _From, St) ->
    case find(Who, St) of
        {ok, N} ->
            transmit(N, text_payload(Text), Boards, St),
            {reply, ok, St};
        error ->
            {reply, {error, {unknown_node, Who, names(St)}}, St}
    end;
handle_call({running, R}, _From, St) ->
    {reply, ok, St#st{running = R}};
handle_call(nodes, _From, St) ->
    {reply, names(St), St}.

handle_cast({on_air, FromBoard, MP}, St) ->
    %% the other boards hear our own transmission
    Others = [B || B <- St#st.boards, B =/= FromBoard],
    [deliver(B, MP, -60 - rand:uniform(30)) || B <- Others],
    {noreply, St}.

handle_info(announce, St) ->
    announce_boards(St),
    [begin
         transmit(N, nodeinfo_payload(N), default, St),
         transmit(N, position_payload(N), default, St)
     end
     || N <- St#st.rnodes],
    {noreply, St};
handle_info(tick, #st{running = false} = St) ->
    erlang:send_after(next_ms(), self(), tick),
    {noreply, St};
handle_info(tick, St) ->
    erlang:send_after(next_ms(), self(), tick),
    {noreply, random_event(St)};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% Events
%%====================================================================

random_event(#st{rnodes = Nodes} = St) ->
    N0 = pick(Nodes),
    R = rand:uniform(100),
    {N, Payload} =
        if
            R =< 40 ->
                {N0, text_payload(pick(?TEXTS))};
            R =< 65 ->
                N1 = N0#rnode{battery = max(5, N0#rnode.battery - rand:uniform(2))},
                {N1, battery_payload(N1)};
            R =< 90 ->
                N1 = N0#rnode{lat = N0#rnode.lat + jitter(),
                              lon = N0#rnode.lon + jitter()},
                {N1, position_payload(N1)};
            true ->
                {N0, nodeinfo_payload(N0)}
        end,
    transmit(N, Payload, default, St),
    St#st{rnodes = lists:keystore(N#rnode.num, #rnode.num, Nodes, N)}.

%% Put one packet "on air": every board in range hears a copy.
transmit(#rnode{num = Num, signal = Sig}, Decoded, Boards0, St) ->
    Boards = case Boards0 of
                 default -> heard_by(Sig, St);
                 List -> List
             end,
    MP = #{<<"from">> => Num,
           <<"to">> => ?MT:broadcast(),
           <<"id">> => rand:uniform(16#FFFFFFFF),
           <<"channel">> => 0,
           <<"hop_limit">> => 3,
           <<"decoded">> => Decoded},
    [begin
         Base = maps:get(B, Sig, -110),
         %% each copy arrives a little later: within the merge window
         Delay = rand:uniform(150),
         timer:apply_after(
           Delay, ?MODULE, deliver, [B, MP, Base + rand:uniform(9) - 5])
     end
     || B <- Boards],
    ok.

%% 50%: every board in range, else one of them
heard_by(Sig, _St) ->
    InRange = maps:keys(Sig),
    case rand:uniform(2) of
        1 -> InRange;
        2 -> [pick(InRange)]
    end.

deliver(Board, MP, Rssi) ->
    lora_mesh_fake_board:hear(
      Board,
      #{<<"packet">> =>
            MP#{<<"rx_rssi">> => Rssi,
                <<"rx_snr">> => snr(Rssi)}}).

announce_boards(St) ->
    Boards = env(meshtastic_boards, []),
    %% each gateway board's NODEINFO is heard by the other boards
    [[deliver(Other,
              #{<<"from">> => Num,
                <<"to">> => ?MT:broadcast(),
                <<"id">> => rand:uniform(16#FFFFFFFF),
                <<"channel">> => 0,
                <<"decoded">> =>
                    #{<<"portnum">> => <<"NODEINFO_APP">>,
                      <<"payload">> =>
                          #{<<"id">> => ?MT:node_id(Num),
                            <<"long_name">> => Long,
                            <<"short_name">> => Short,
                            <<"hw_model">> => <<"HELTEC_V4">>}}},
              -75)
      || Other <- St#st.boards, Other =/= B]
     || {B, _Port, Num, Long, Short} <- Boards],
    ok.

%%====================================================================
%% Payloads (field names as in Meshtastic protobufs)
%%====================================================================

text_payload(Text) ->
    #{<<"portnum">> => <<"TEXT_MESSAGE_APP">>,
      <<"payload">> => Text}.

battery_payload(#rnode{battery = B}) ->
    #{<<"portnum">> => <<"TELEMETRY_APP">>,
      <<"payload">> =>
          #{<<"device_metrics">> =>
                #{<<"battery_level">> => B,
                  <<"voltage">> => round((3.3 + B * 0.009) * 100) / 100}}}.

position_payload(#rnode{lat = Lat, lon = Lon}) ->
    #{<<"portnum">> => <<"POSITION_APP">>,
      <<"payload">> =>
          #{<<"latitude_i">> => round(Lat * 1.0e7),
            <<"longitude_i">> => round(Lon * 1.0e7),
            <<"altitude">> => 80 + rand:uniform(40)}}.

nodeinfo_payload(#rnode{num = Num, long = Long, short = Short}) ->
    #{<<"portnum">> => <<"NODEINFO_APP">>,
      <<"payload">> =>
          #{<<"id">> => ?MT:node_id(Num),
            <<"long_name">> => Long,
            <<"short_name">> => Short,
            <<"hw_model">> => <<"HELTEC_V3">>}}.

%%====================================================================
%% The imaginary neighbourhood (around Taichung, for the map)
%%====================================================================

remote_nodes() ->
    [#rnode{num = 16#a1c3e001,
            long = <<"Alice Handheld">>,
            short = <<"ALC">>,
            lat = 24.1477, lon = 120.6736,
            battery = 92,
            signal = #{home => -82, hill => -101}},
     #rnode{num = 16#b0b0ca12,
            long = <<"Bob Car">>,
            short = <<"BOB">>,
            lat = 24.1621, lon = 120.6470,
            battery = 77,
            signal = #{home => -95, hill => -88}},
     #rnode{num = 16#3e47a001,
            long = <<"Weather Hill">>,
            short = <<"WX01">>,
            lat = 24.1800, lon = 120.7020,
            battery = 64,
            %% only the hill board can hear the weather station
            signal = #{hill => -79}}].

%%====================================================================
%% Helpers
%%====================================================================

find(Who, #st{rnodes = Nodes}) ->
    W = string:lowercase(Who),
    case [N || N <- Nodes,
               string:prefix(string:lowercase(N#rnode.long), W) =/= nomatch
                   orelse string:lowercase(N#rnode.short) =:= W] of
        [N | _] -> {ok, N};
        [] -> error
    end.

names(#st{rnodes = Nodes}) ->
    [N#rnode.long || N <- Nodes].

snr(Rssi) ->
    round((Rssi + 120) / 4 * 10) / 10.

jitter() ->
    (rand:uniform() - 0.5) / 500.

pick(List) ->
    lists:nth(rand:uniform(length(List)), List).

next_ms() ->
    {Lo, Hi} = env(interval_ms, {2500, 6000}),
    Lo + rand:uniform(max(1, Hi - Lo)).

name(Who) ->
    unicode:characters_to_binary(Who).

text(T) ->
    unicode:characters_to_binary(T).

env(K, D) ->
    application:get_env(lora_mesh_demo, K, D).
