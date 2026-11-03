%% lora_mesh_meshcore_node -- one bridge per MeshCore companion radio.
%%
%%   connect   -> APP_START               -> radio replies SELF_INFO
%%   ADVERT            -> name (+ position)  -> router
%%   CONTACT_MSG_RECV  -> text               -> router
%%   every battery_poll_ms: GET_BATTERY -> BATTERY -> battery of the radio
%%   send_text/3       -> SEND_TXT_MSG (direct) or
%%                        SEND_CHANNEL_TXT_MSG (to "^all", channel 0)
%%
%% MeshCore messages carry no packet id, so the router's dedup id is a
%% hash of (sender timestamp, text): the same message heard by two
%% radios still merges into one.

-module(lora_mesh_meshcore_node).
-behaviour(gen_server).

-include_lib("lora_mesh_core/include/lora_mesh.hrl").

-export([start_link/3,
         send_text/3]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-define(CODEC, lora_mesh_meshcore_codec).
-define(RETRY_MS, 2000).

-record(st,
        {name       :: atom(),
         host       :: string(),
         port       :: inet:port_number(),
         sock       :: gen_tcp:socket() | undefined,
         buf = <<>> :: binary(),
         self_id    :: binary() | undefined}).

%%====================================================================
%% API
%%====================================================================

start_link(Name, Host, Port) ->
    gen_server:start_link(
      {local, list_to_atom("lora_mesh_meshcore_node_" ++ atom_to_list(Name))},
      ?MODULE,
      {Name, Host, Port},
      []).

send_text(Pid, To, Text) ->
    gen_server:cast(Pid, {send_text, To, Text}).

%%====================================================================
%% gen_server
%%====================================================================

init({Name, Host, Port}) ->
    ok = lora_mesh_registry:register_gateway(Name, meshcore, ?MODULE),
    self() ! connect,
    erlang:send_after(poll_ms(), self(), poll_battery),
    {ok, #st{name = Name, host = Host, port = Port}}.

handle_call(_Msg, _From, St) ->
    {reply, error, St}.

handle_cast({send_text, _To, _Text}, #st{sock = undefined} = St) ->
    logger:warning("~s: not connected, text dropped", [St#st.name]),
    {noreply, St};
handle_cast({send_text, <<"^all">>, Text}, St) ->
    send(#{<<"code">> => <<"SEND_CHANNEL_TXT_MSG">>,
           <<"channel_idx">> => 0,
           <<"text">> => Text},
         St),
    logger:notice("~s: TX channel 0: ~ts", [St#st.name, Text]),
    {noreply, St};
handle_cast({send_text, To, Text}, St) ->
    send(#{<<"code">> => <<"SEND_TXT_MSG">>,
           <<"pubkey_prefix">> => To,
           <<"text">> => Text},
         St),
    logger:notice("~s: TX to ~s: ~ts", [St#st.name, To, Text]),
    {noreply, St}.

handle_info(connect, St) ->
    {noreply, connect(St)};
handle_info(poll_battery, St) ->
    erlang:send_after(poll_ms(), self(), poll_battery),
    case St#st.sock of
        undefined -> ok;
        _ -> send(#{<<"code">> => <<"GET_BATTERY">>}, St)
    end,
    {noreply, St};
handle_info({tcp, Sock, Data}, #st{sock = Sock, buf = Buf} = St) ->
    ok = inet:setopts(Sock, [{active, once}]),
    {Frames, Rest} = ?CODEC:unframe(to_app, <<Buf/binary, Data/binary>>),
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
              "~s: connected to MeshCore radio at ~s:~p",
              [Name, Host, Port]),
            St1 = St#st{sock = Sock, buf = <<>>},
            send(#{<<"code">> => <<"APP_START">>,
                   <<"app_name">> => <<"lora_mesh">>},
                 St1),
            send(#{<<"code">> => <<"GET_BATTERY">>}, St1),
            lora_mesh_registry:gateway_status(Name, true),
            St1;
        {error, _} ->
            erlang:send_after(?RETRY_MS, self(), connect),
            St
    end.

lost(Why, #st{name = Name} = St) ->
    logger:warning("~s: radio connection lost (~p), retrying", [Name, Why]),
    lora_mesh_registry:gateway_status(Name, false),
    erlang:send_after(?RETRY_MS, self(), connect),
    St#st{sock = undefined, buf = <<>>}.

send(Map, #st{sock = Sock}) ->
    gen_tcp:send(Sock, ?CODEC:frame(to_radio, Map)).

poll_ms() ->
    application:get_env(lora_mesh_meshcore, battery_poll_ms, 30000).

%%====================================================================
%% Radio -> app
%%====================================================================

from_radio(#{<<"code">> := <<"SELF_INFO">>} = M, St) ->
    Id = ?CODEC:short_id(maps:get(<<"public_key">>, M)),
    logger:info("~s: radio is ~s", [St#st.name, Id]),
    %% our own radio is a node too: announce its name
    in(St, Id, name(Id, 0),
       name,
       #{long_name => maps:get(<<"name">>, M, Id),
         short_name => null}),
    St#st{self_id = Id};

from_radio(#{<<"code">> := <<"ADVERT">>} = M, St) ->
    Id = ?CODEC:short_id(maps:get(<<"public_key">>, M)),
    Ts = maps:get(<<"timestamp">>, M, 0),
    Name = maps:get(<<"name">>, M, Id),
    in(St, Id, name(Id, Ts), name,
       #{long_name => Name, short_name => null}),
    case M of
        #{<<"lat">> := Lat, <<"lon">> := Lon} when Lat =/= 0 ->
            in(St, Id, erlang:phash2({pos, Id, Ts}), position,
               #{lat => Lat, lon => Lon});
        _ ->
            ok
    end,
    St;

from_radio(#{<<"code">> := <<"CONTACT_MSG_RECV">>} = M, St) ->
    Id = ?CODEC:short_id(maps:get(<<"pubkey_prefix">>, M)),
    Ts = maps:get(<<"sender_timestamp">>, M, 0),
    Text = maps:get(<<"text">>, M, <<>>),
    in(St, Id, erlang:phash2({Ts, Text}), text,
       #{text => Text},
       maps:get(<<"snr">>, M, undefined),
       St#st.self_id),
    St;

from_radio(#{<<"code">> := <<"BATTERY">>, <<"millivolts">> := MV}, St)
  when St#st.self_id =/= undefined ->
    Id = St#st.self_id,
    in(St, Id, erlang:phash2({batt, Id, erlang:system_time(second)}),
       battery,
       #{battery => percent(MV),
         voltage => MV / 1000}),
    St;

from_radio(#{<<"code">> := <<"SENT">>}, St) ->
    St;
from_radio(Other, St) ->
    logger:debug("~s: ignored ~p", [St#st.name, Other]),
    St.

in(St, From, Id, Type, Data) ->
    in(St, From, Id, Type, Data, undefined, <<"^all">>).

in(St, From, Id, Type, Data, Snr, To) ->
    lora_mesh_router:in(
      #packet{net = meshcore,
              from = From,
              to = case To of
                       undefined -> <<"^all">>;
                       _ -> To
                   end,
              id = Id,
              type = Type,
              data = Data,
              gateway = St#st.name,
              rssi = undefined,
              snr = Snr,
              rx_time = erlang:system_time(millisecond)}).

name(Id, Ts) ->
    erlang:phash2({name, Id, Ts}).

%% LiPo: 3.3 V empty .. 4.2 V full
percent(MV) ->
    P = round((MV - 3300) / 9),
    max(0, min(100, P)).
