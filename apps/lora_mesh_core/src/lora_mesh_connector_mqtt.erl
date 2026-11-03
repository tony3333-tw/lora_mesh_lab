%% lora_mesh_connector_mqtt -- the MQTT side of the bridge.
%%
%% Topics (prefix "mesh" is configurable):
%%
%%   mesh/rx                    out   every merged packet (JSON)
%%   mesh/node/<net>/<id>       out   node info, retained
%%   mesh/gateway/<name>        out   gateway connected?, retained
%%   mesh/tx                    in    {"net","to","text","via"?}
%%   mesh/tx/result             out   what happened to a mesh/tx request
%%
%% Messages on mesh/tx are handed to a gateway (bridge) which puts them
%% on air.

-module(lora_mesh_connector_mqtt).
-behaviour(gen_server).

-include("lora_mesh.hrl").

-export([start_link/0,
         publish_rx/1,
         publish_node/1,
         publish_gateway/1,
         send/3,
         send/4]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-record(st,
        {mqtt   :: pid(),
         prefix :: binary()}).

%%====================================================================
%% API
%%====================================================================

start_link() ->
    gen_server:start_link(
      {local, ?MODULE},
      ?MODULE,
      [],
      []).

publish_rx(Map) ->
    gen_server:cast(?MODULE, {publish, <<"rx">>, Map, false}).

publish_node(#{net := Net, id := Id} = Map) ->
    Topic = [<<"node/">>, atom_to_binary(Net), $/, Id],
    gen_server:cast(?MODULE, {publish, Topic, Map, true}).

publish_gateway(#{name := Name} = Map) ->
    Topic = [<<"gateway/">>, atom_to_binary(Name)],
    gen_server:cast(?MODULE, {publish, Topic, Map, true}).

%% Send a text on the mesh from Erlang (same path as mesh/tx).
send(Net, To, Text) ->
    send(Net, To, Text, undefined).

send(Net, To, Text, Via) ->
    tx(#{<<"net">> => atom_to_binary(Net),
         <<"to">> => iolist_to_binary(To),
         <<"text">> => unicode:characters_to_binary(Text),
         <<"via">> => Via}).

%%====================================================================
%% gen_server
%%====================================================================

init([]) ->
    Conf = application:get_env(lora_mesh_core, mqtt, #{}),
    Prefix = iolist_to_binary(
               application:get_env(lora_mesh_core, topic_prefix, "mesh")),
    {ok, Pid} = lora_mesh_mqtt:start_link(Conf#{owner => self()}),
    lora_mesh_mqtt:subscribe(Pid, [<<Prefix/binary, "/tx">>]),
    {ok, #st{mqtt = Pid, prefix = Prefix}}.

handle_call(_Msg, _From, St) ->
    {reply, error, St}.

handle_cast({publish, Topic, Map, Retain}, St) ->
    lora_mesh_mqtt:publish(
      St#st.mqtt,
      [St#st.prefix, $/, Topic],
      json:encode(Map),
      #{retain => Retain}),
    {noreply, St}.

handle_info({mqtt, _Pid, connected}, St) ->
    republish_all(),
    {noreply, St};
handle_info({mqtt, _Pid, disconnected}, St) ->
    {noreply, St};
handle_info({mqtt, _Pid, publish, Topic, Payload}, #st{prefix = P} = St) ->
    TxTopic = <<P/binary, "/tx">>,
    case Topic of
        TxTopic ->
            handle_tx(Payload, St);
        _ ->
            ok
    end,
    {noreply, St};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% mesh/tx
%%====================================================================

handle_tx(Payload, St) ->
    Result =
        try json:decode(Payload) of
            #{} = Req ->
                tx(Req);
            _ ->
                {error, <<"expected a JSON object">>}
        catch
            _:_ ->
                {error, <<"invalid JSON">>}
        end,
    report(Result, Payload, St).

tx(#{<<"text">> := Text} = Req) when is_binary(Text) ->
    Net = net(maps:get(<<"net">>, Req, <<"meshtastic">>)),
    To = maps:get(<<"to">>, Req, <<"^all">>),
    Via = case maps:get(<<"via">>, Req, null) of
              null -> undefined;
              V -> V
          end,
    case {Net, lora_mesh_registry:pick_gateway(Net, Via)} of
        {error, _} ->
            {error, <<"unknown net">>};
        {_, {ok, #gateway{name = G, module = M, pid = Pid}}} ->
            M:send_text(Pid, To, Text),
            {ok, G};
        {_, {error, no_gateway}} ->
            {error, <<"no connected gateway for that net">>}
    end;
tx(_) ->
    {error, <<"missing \"text\"">>}.

report(Result, Payload, St) ->
    Map = case Result of
              {ok, Gw} ->
                  #{ok => true, gateway => Gw};
              {error, Why} ->
                  logger:warning("mesh/tx rejected: ~s", [Why]),
                  #{ok => false, error => Why}
          end,
    lora_mesh_mqtt:publish(
      St#st.mqtt,
      [St#st.prefix, <<"/tx/result">>],
      json:encode(Map#{request => Payload})).

net(<<"meshtastic">>) -> meshtastic;
net(<<"meshcore">>) -> meshcore;
net(_) -> error.

%% After (re)connecting, re-send retained state the broker may have
%% lost (e.g. broker restarted without persistence).
republish_all() ->
    [publish_node(lora_mesh_registry:node_map(N))
     || N <- lora_mesh_registry:list()],
    [publish_gateway(#{name => G#gateway.name,
                       net => G#gateway.net,
                       connected => G#gateway.connected})
     || G <- lora_mesh_registry:gateways()],
    ok.
