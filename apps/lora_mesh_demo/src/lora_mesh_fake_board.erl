%% lora_mesh_fake_board -- pretends to be a Heltec V4 on Wi-Fi.
%%
%% It listens on a TCP port exactly where a real board would be
%% (Meshtastic: 4403), speaks the same framing, and accepts one client
%% (the bridge).  What it "hears on air" comes from the demo
%% generators via hear/2; what the bridge asks it to transmit is
%% logged and handed back to the generator via on_air/2, so the
%% other boards can hear it.
%%
%% Pull the plug: lora_mesh_fake_board:power(home, off).

-module(lora_mesh_fake_board).
-behaviour(gen_server).

-export([start_link/4,
         hear/2,
         power/2,
         connected/1]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-define(MT, lora_mesh_meshtastic_codec).
-define(MC, lora_mesh_meshcore_codec).

-record(st,
        {name        :: atom(),
         net         :: meshtastic | meshcore,
         port        :: inet:port_number(),
         self        :: map(),
         lsock       :: gen_tcp:socket() | undefined,
         sock        :: gen_tcp:socket() | undefined,
         buf = <<>>  :: binary(),
         power = on  :: on | off}).

%%====================================================================
%% API
%%====================================================================

start_link(Name, Net, Port, Self) ->
    gen_server:start_link(
      {local, reg(Name)},
      ?MODULE,
      {Name, Net, Port, Self},
      []).

%% The board receives something over the air.  Map is a Meshtastic
%% MeshPacket (protobuf field names) or a MeshCore radio->app frame.
hear(Name, Map) ->
    gen_server:cast(reg(Name), {hear, Map}).

%% Simulate unplugging / re-plugging the board.
power(Name, OnOff) when OnOff =:= on; OnOff =:= off ->
    gen_server:call(reg(Name), {power, OnOff}).

connected(Name) ->
    gen_server:call(reg(Name), connected).

%%====================================================================
%% gen_server
%%====================================================================

init({Name, Net, Port, Self}) ->
    St = #st{name = Name, net = Net, port = Port, self = Self},
    {ok, listen(St)}.

handle_call({power, off}, _From, St) ->
    logger:notice("[~s] power OFF (board unplugged)", [St#st.name]),
    catch gen_tcp:close(St#st.sock),
    catch gen_tcp:close(St#st.lsock),
    {reply, ok, St#st{power = off, sock = undefined, lsock = undefined}};
handle_call({power, on}, _From, #st{power = off} = St) ->
    logger:notice("[~s] power ON", [St#st.name]),
    {reply, ok, listen(St#st{power = on})};
handle_call({power, on}, _From, St) ->
    {reply, ok, St};
handle_call(connected, _From, St) ->
    {reply, St#st.sock =/= undefined, St}.

handle_cast({hear, _Map}, #st{sock = undefined} = St) ->
    %% nobody connected (or board off): the radio still "hears" it,
    %% but there is no app to tell
    {noreply, St};
handle_cast({hear, Map}, St) ->
    to_app(Map, St),
    {noreply, St}.

handle_info({accepted, LSock, Sock}, #st{lsock = LSock} = St) ->
    %% one client at a time, like a real board: drop the old one
    catch gen_tcp:close(St#st.sock),
    ok = inet:setopts(Sock, [{active, once}]),
    logger:info("[~s] bridge connected", [St#st.name]),
    {noreply, St#st{sock = Sock, buf = <<>>}};
handle_info({accepted, _OldLSock, Sock}, St) ->
    gen_tcp:close(Sock),
    {noreply, St};

handle_info({tcp, Sock, Data}, #st{sock = Sock, buf = Buf} = St) ->
    ok = inet:setopts(Sock, [{active, once}]),
    {Frames, Rest} = unframe(<<Buf/binary, Data/binary>>, St),
    St1 = St#st{buf = Rest},
    lists:foreach(fun(F) -> from_app(F, St1) end, Frames),
    {noreply, St1};
handle_info({tcp_closed, Sock}, #st{sock = Sock} = St) ->
    logger:info("[~s] bridge disconnected", [St#st.name]),
    {noreply, St#st{sock = undefined}};
handle_info({tcp_error, Sock, _}, #st{sock = Sock} = St) ->
    {noreply, St#st{sock = undefined}};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% Listening
%%====================================================================

listen(#st{port = Port, name = Name} = St) ->
    Opts = [binary,
            {packet, raw},
            {active, false},
            {reuseaddr, true},
            {ip, {127, 0, 0, 1}}],
    {ok, LSock} = gen_tcp:listen(Port, Opts),
    Self = self(),
    spawn_link(fun() -> acceptor(Self, LSock) end),
    logger:info("[~s] fake ~s board listening on 127.0.0.1:~p",
                [Name, St#st.net, Port]),
    St#st{lsock = LSock}.

acceptor(Owner, LSock) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            ok = gen_tcp:controlling_process(Sock, Owner),
            Owner ! {accepted, LSock, Sock},
            acceptor(Owner, LSock);
        {error, _} ->
            ok   % listen socket closed (power off)
    end.

%%====================================================================
%% App -> radio (requests from the bridge)
%%====================================================================

unframe(Bin, #st{net = meshtastic}) ->
    ?MT:unframe(Bin);
unframe(Bin, #st{net = meshcore}) ->
    ?MC:unframe(to_radio, Bin).

%% --- Meshtastic ---------------------------------------------------

from_app(#{<<"want_config_id">> := CfgId}, #st{net = meshtastic, self = S} = St) ->
    #{num := Num, long_name := Long, short_name := Short} = S,
    to_app(#{<<"my_info">> => #{<<"my_node_num">> => Num}}, St),
    to_app(#{<<"node_info">> =>
                 #{<<"num">> => Num,
                   <<"user">> =>
                       #{<<"id">> => ?MT:node_id(Num),
                         <<"long_name">> => Long,
                         <<"short_name">> => Short,
                         <<"hw_model">> => <<"HELTEC_V4">>}}},
           St),
    to_app(#{<<"config_complete_id">> => CfgId}, St);

from_app(#{<<"packet">> := MP}, #st{net = meshtastic, self = S} = St) ->
    #{num := Num} = S,
    Out = MP#{<<"from">> => Num},
    Text = maps:get(<<"payload">>, maps:get(<<"decoded">>, MP, #{}), <<>>),
    logger:notice("[~s] TX on air: ~ts", [St#st.name, Text]),
    lora_mesh_demo_meshtastic:on_air(St#st.name, Out);

%% --- MeshCore -----------------------------------------------------

from_app(#{<<"code">> := <<"APP_START">>}, #st{net = meshcore, self = S} = St) ->
    #{public_key := Key, long_name := Long} = S,
    to_app(#{<<"code">> => <<"SELF_INFO">>,
             <<"public_key">> => Key,
             <<"name">> => Long},
           St);

from_app(#{<<"code">> := <<"GET_BATTERY">>}, #st{net = meshcore} = St) ->
    to_app(#{<<"code">> => <<"BATTERY">>,
             <<"millivolts">> => 3950 + rand:uniform(150)},
           St);

from_app(#{<<"code">> := Code, <<"text">> := Text} = M, #st{net = meshcore} = St)
  when Code =:= <<"SEND_TXT_MSG">>;
       Code =:= <<"SEND_CHANNEL_TXT_MSG">> ->
    logger:notice("[~s] TX on air: ~ts", [St#st.name, Text]),
    to_app(#{<<"code">> => <<"SENT">>}, St),
    lora_mesh_demo_meshcore:on_air(St#st.name, M);

from_app(Other, St) ->
    logger:debug("[~s] ignored ~p", [St#st.name, Other]).

%%====================================================================
%% Radio -> app
%%====================================================================

to_app(Map, #st{net = meshtastic, sock = Sock}) when Sock =/= undefined ->
    gen_tcp:send(Sock, ?MT:frame(Map));
to_app(Map, #st{net = meshcore, sock = Sock}) when Sock =/= undefined ->
    gen_tcp:send(Sock, ?MC:frame(to_app, Map));
to_app(_Map, _St) ->
    ok.

reg(Name) ->
    list_to_atom("lora_mesh_fake_board_" ++ atom_to_list(Name)).
