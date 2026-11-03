%% lora_mesh_node -- one bridge per Meshtastic board ("home", "hill").
%%
%%   connect TCP  ->  send want_config  ->  board replies my_info, ...
%%   every FromRadio.packet  ->  #packet{}  ->  lora_mesh_router:in/1
%%   send_text/3             ->  ToRadio.packet on the same socket
%%
%% If the board is unreachable (off, rebooting, Wi-Fi down) the bridge
%% keeps retrying; the gateway shows as disconnected meanwhile.

-module(lora_mesh_node).
-behaviour(gen_server).

-include_lib("lora_mesh_core/include/lora_mesh.hrl").

-export([start_link/3,
         send_text/3,
         whereis_gw/1]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-define(RETRY_MS, 2000).

-record(st,
        {name        :: atom(),
         host        :: string(),
         port        :: inet:port_number(),
         sock        :: gen_tcp:socket() | undefined,
         buf = <<>>  :: binary(),
         my_num      :: integer() | undefined}).

-define(CODEC, lora_mesh_meshtastic_codec).

%%====================================================================
%% API
%%====================================================================

start_link(Name, Host, Port) ->
    gen_server:start_link(
      {local, reg_name(Name)},
      ?MODULE,
      {Name, Host, Port},
      []).

%% Called by lora_mesh_connector_mqtt for mesh/tx.
send_text(Pid, To, Text) ->
    gen_server:cast(Pid, {send_text, To, Text}).

whereis_gw(Name) ->
    whereis(reg_name(Name)).

%%====================================================================
%% gen_server
%%====================================================================

init({Name, Host, Port}) ->
    ok = lora_mesh_registry:register_gateway(Name, meshtastic, ?MODULE),
    self() ! connect,
    {ok, #st{name = Name, host = Host, port = Port}}.

handle_call(_Msg, _From, St) ->
    {reply, error, St}.

handle_cast({send_text, _To, _Text}, #st{sock = undefined} = St) ->
    logger:warning("~s: not connected, text dropped", [St#st.name]),
    {noreply, St};
handle_cast({send_text, To, Text}, St) ->
    Packet =
        #{<<"packet">> =>
              #{<<"to">> => ?CODEC:node_num(To),
                <<"channel">> => 0,
                <<"id">> => rand:uniform(16#FFFFFFFF),
                <<"hop_limit">> => 3,
                <<"decoded">> =>
                    #{<<"portnum">> => <<"TEXT_MESSAGE_APP">>,
                      <<"payload">> => Text}}},
    send(Packet, St),
    logger:notice("~s: TX to ~s: ~ts", [St#st.name, To, Text]),
    {noreply, St}.

handle_info(connect, St) ->
    {noreply, connect(St)};

handle_info({tcp, Sock, Data}, #st{sock = Sock, buf = Buf} = St) ->
    ok = inet:setopts(Sock, [{active, once}]),
    {Frames, Rest} = ?CODEC:unframe(<<Buf/binary, Data/binary>>),
    St1 = lists:foldl(fun from_radio/2, St#st{buf = Rest}, Frames),
    {noreply, St1};

handle_info({tcp_closed, Sock}, #st{sock = Sock} = St) ->
    {noreply, lost(closed, St)};
handle_info({tcp_error, Sock, Why}, #st{sock = Sock} = St) ->
    {noreply, lost(Why, St)};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% Connection
%%====================================================================

connect(#st{name = Name, host = Host, port = Port} = St) ->
    Opts = [binary,
            {active, once},
            {packet, raw},
            {nodelay, true}],
    case gen_tcp:connect(Host, Port, Opts, 3000) of
        {ok, Sock} ->
            logger:notice(
              "~s: connected to Meshtastic board at ~s:~p",
              [Name, Host, Port]),
            St1 = St#st{sock = Sock, buf = <<>>},
            send(#{<<"want_config_id">> => rand:uniform(16#FFFF)}, St1),
            lora_mesh_registry:gateway_status(Name, true),
            St1;
        {error, _} ->
            erlang:send_after(?RETRY_MS, self(), connect),
            St
    end.

lost(Why, #st{name = Name} = St) ->
    logger:warning("~s: board connection lost (~p), retrying", [Name, Why]),
    lora_mesh_registry:gateway_status(Name, false),
    erlang:send_after(?RETRY_MS, self(), connect),
    St#st{sock = undefined, buf = <<>>}.

send(Map, #st{sock = Sock}) ->
    gen_tcp:send(Sock, ?CODEC:frame(Map)).

%%====================================================================
%% FromRadio
%%====================================================================

from_radio(#{<<"my_info">> := #{<<"my_node_num">> := Num}}, St) ->
    logger:info(
      "~s: board is ~s",
      [St#st.name, ?CODEC:node_id(Num)]),
    St#st{my_num = Num};
from_radio(#{<<"packet">> := MP}, St) ->
    case to_packet(MP, St) of
        {ok, P} -> lora_mesh_router:in(P);
        skip -> ok
    end,
    St;
%% the board's own node record from the config dump: gives the
%% gateway's own node a name
from_radio(#{<<"node_info">> := #{<<"num">> := Num,
                                  <<"user">> := User}}, St) ->
    lora_mesh_router:in(
      #packet{net = meshtastic,
              from = ?CODEC:node_id(Num),
              to = <<"^all">>,
              id = erlang:phash2({node_info, Num}),
              type = name,
              data = #{long_name => maps:get(<<"long_name">>, User, null),
                       short_name => maps:get(<<"short_name">>, User, null),
                       hw_model => maps:get(<<"hw_model">>, User, null)},
              gateway = St#st.name,
              rx_time = erlang:system_time(millisecond)}),
    St;
from_radio(#{<<"config_complete_id">> := _}, St) ->
    St;
from_radio(Other, St) ->
    logger:debug("~s: ignored ~p", [St#st.name, Other]),
    St.

%% MeshPacket (protobuf field names) -> #packet{}
to_packet(#{<<"from">> := From,
            <<"id">> := Id,
            <<"decoded">> := #{<<"portnum">> := Port} = Dec} = MP,
          St) ->
    Payload = maps:get(<<"payload">>, Dec, null),
    {Type, Data} = decode_app(Port, Payload),
    {ok,
     #packet{net = meshtastic,
             from = ?CODEC:node_id(From),
             to = to_id(maps:get(<<"to">>, MP, ?CODEC:broadcast())),
             id = Id,
             type = Type,
             data = Data,
             gateway = St#st.name,
             rssi = maps:get(<<"rx_rssi">>, MP, undefined),
             snr = maps:get(<<"rx_snr">>, MP, undefined),
             rx_time = erlang:system_time(millisecond)}};
to_packet(_Encrypted, _St) ->
    %% no "decoded" part: encrypted for a channel we don't have
    skip.

decode_app(<<"TEXT_MESSAGE_APP">>, Text) when is_binary(Text) ->
    {text, #{text => Text}};
decode_app(<<"TELEMETRY_APP">>,
           #{<<"device_metrics">> := DM}) ->
    {battery,
     #{battery => maps:get(<<"battery_level">>, DM, undefined),
       voltage => maps:get(<<"voltage">>, DM, undefined)}};
decode_app(<<"POSITION_APP">>, #{<<"latitude_i">> := LatI,
                                 <<"longitude_i">> := LonI}) ->
    {position,
     #{lat => LatI / 1.0e7,
       lon => LonI / 1.0e7}};
decode_app(<<"NODEINFO_APP">>, #{<<"long_name">> := Long} = U) ->
    {name,
     #{long_name => Long,
       short_name => maps:get(<<"short_name">>, U, undefined),
       hw_model => maps:get(<<"hw_model">>, U, null)}};
decode_app(Port, _Payload) ->
    {other, #{portnum => Port}}.

to_id(Num) ->
    case Num =:= ?CODEC:broadcast() of
        true -> <<"^all">>;
        false -> ?CODEC:node_id(Num)
    end.

reg_name(Name) ->
    list_to_atom("lora_mesh_node_" ++ atom_to_list(Name)).
