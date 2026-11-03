%% lora_mesh_registry -- the node list (and the gateway list).
%%
%% Nodes live in a public ETS table, so reads (list/0, name_of/2) never
%% wait on this process; only writes go through the gen_server.
%% After every change the node is published (retained) on
%% mesh/node/<net>/<id>, so any MQTT client that connects later still
%% gets the full node list immediately.

-module(lora_mesh_registry).
-behaviour(gen_server).

-include("lora_mesh.hrl").

-export([start_link/0,
         heard/3,
         list/0,
         list/1,
         get/2,
         name_of/2,
         register_gateway/3,
         gateway_status/2,
         gateways/0,
         pick_gateway/2,
         node_map/1]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-define(NODES, lora_mesh_nodes).
-define(GWS, lora_mesh_gateways).

%%====================================================================
%% API
%%====================================================================

start_link() ->
    gen_server:start_link(
      {local, ?MODULE},
      ?MODULE,
      [],
      []).

heard(#packet{} = P, Vias, Updates) ->
    gen_server:cast(?MODULE, {heard, P, Vias, Updates}).

list() ->
    lists:keysort(#mesh_node.key, ets:tab2list(?NODES)).

list(Net) ->
    [N || #mesh_node{net = X} = N <- list(), X =:= Net].

get(Net, Id) ->
    case ets:lookup(?NODES, {Net, Id}) of
        [N] -> {ok, N};
        [] -> not_found
    end.

%% Best human name we know, else the id.
name_of(Net, Id) ->
    case get(Net, Id) of
        {ok, #mesh_node{long_name = Name}} when Name =/= undefined ->
            Name;
        _ ->
            Id
    end.

%% Called by a bridge when it starts.  Module must export
%% send_text(Pid, To :: binary(), Text :: binary()).
register_gateway(Name, Net, Module) ->
    gen_server:call(
      ?MODULE,
      {register_gateway, Name, Net, Module, self()}).

gateway_status(Name, Connected) ->
    gen_server:cast(?MODULE, {gateway_status, Name, Connected}).

gateways() ->
    lists:keysort(#gateway.name, ets:tab2list(?GWS)).

%% Which gateway should transmit?  The one asked for (Via), else the
%% first connected gateway of that network.
pick_gateway(Net, Via) ->
    Ok = [G || #gateway{net = N, connected = true} = G <- gateways(),
               N =:= Net],
    case Via of
        undefined ->
            first(Ok);
        _ ->
            first([G || #gateway{name = Name} = G <- Ok,
                        atom_to_binary(Name) =:= Via])
    end.

node_map(#mesh_node{} = N) ->
    #{net => N#mesh_node.net,
      id => N#mesh_node.id,
      long_name => null_if_undef(N#mesh_node.long_name),
      short_name => null_if_undef(N#mesh_node.short_name),
      battery => null_if_undef(N#mesh_node.battery),
      voltage => null_if_undef(N#mesh_node.voltage),
      lat => null_if_undef(N#mesh_node.lat),
      lon => null_if_undef(N#mesh_node.lon),
      last_heard => null_if_undef(N#mesh_node.last_heard),
      heard_by => N#mesh_node.heard_by,
      packets => N#mesh_node.packets}.

%%====================================================================
%% gen_server
%%====================================================================

init([]) ->
    ets:new(?NODES,
            [named_table,
             set,
             protected,
             {keypos, #mesh_node.key},
             {read_concurrency, true}]),
    ets:new(?GWS,
            [named_table,
             set,
             protected,
             {keypos, #gateway.name},
             {read_concurrency, true}]),
    {ok, #{}}.

handle_call({register_gateway, Name, Net, Module, Pid}, _From, St) ->
    erlang:monitor(process, Pid),
    G = #gateway{name = Name,
                 net = Net,
                 module = Module,
                 pid = Pid,
                 connected = false},
    true = ets:insert(?GWS, G),
    publish_gateway(G),
    {reply, ok, St}.

handle_cast({heard, P, Vias, Updates}, St) ->
    N = update_node(P, Vias, Updates),
    true = ets:insert(?NODES, N),
    lora_mesh_connector_mqtt:publish_node(node_map(N)),
    {noreply, St};
handle_cast({gateway_status, Name, Connected}, St) ->
    case ets:lookup(?GWS, Name) of
        [G] ->
            G1 = G#gateway{connected = Connected},
            true = ets:insert(?GWS, G1),
            publish_gateway(G1);
        [] ->
            ok
    end,
    {noreply, St}.

handle_info({'DOWN', _Ref, process, Pid, _Reason}, St) ->
    [begin
         G1 = G#gateway{connected = false},
         ets:insert(?GWS, G1),
         publish_gateway(G1)
     end
     || #gateway{pid = P} = G <- gateways(), P =:= Pid],
    {noreply, St};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% Internals
%%====================================================================

update_node(#packet{net = Net, from = Id}, Vias, Updates) ->
    N0 = case get(Net, Id) of
             {ok, N} -> N;
             not_found -> #mesh_node{key = {Net, Id}, net = Net, id = Id}
         end,
    N1 = maps:fold(fun set_field/3, N0, Updates),
    N1#mesh_node{last_heard = erlang:system_time(second),
                 heard_by = [V#via.gateway || V <- Vias],
                 packets = N0#mesh_node.packets + 1}.

set_field(_K, undefined, N) -> N;
set_field(battery, V, N) -> N#mesh_node{battery = V};
set_field(voltage, V, N) -> N#mesh_node{voltage = V};
set_field(lat, V, N) -> N#mesh_node{lat = V};
set_field(lon, V, N) -> N#mesh_node{lon = V};
set_field(long_name, V, N) -> N#mesh_node{long_name = V};
set_field(short_name, V, N) -> N#mesh_node{short_name = V};
set_field(_K, _V, N) -> N.

publish_gateway(#gateway{name = Name, net = Net, connected = C}) ->
    lora_mesh_connector_mqtt:publish_gateway(
      #{name => Name,
        net => Net,
        connected => C}).

first([]) -> {error, no_gateway};
first([G | _]) -> {ok, G}.

null_if_undef(undefined) -> null;
null_if_undef(V) -> V.
