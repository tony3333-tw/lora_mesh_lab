%% lora_mesh_handler -- decide what a (merged) packet means.
%%
%%   text      -> chat message           -> publish on mesh/rx
%%   battery   -> node battery / voltage -> registry + mesh/rx
%%   position  -> node lat / lon         -> registry + mesh/rx
%%   name      -> node long/short name   -> registry + mesh/rx
%%
%% Every packet, whatever its type, also marks the sender as "heard".
%% Runs inside the router process (plain function calls, no state).

-module(lora_mesh_handler).

-include("lora_mesh.hrl").

-export([handle/2,
         to_map/2]).

handle(#packet{} = P, Vias) ->
    Updates = updates(P),
    lora_mesh_registry:heard(P, Vias, Updates),
    lora_mesh_connector_mqtt:publish_rx(to_map(P, Vias)),
    log(P, Vias),
    ok.

%% Fields of #mesh_node{} this packet changes.
updates(#packet{type = battery, data = D}) ->
    #{battery => maps:get(battery, D, undefined),
      voltage => maps:get(voltage, D, undefined)};
updates(#packet{type = position, data = D}) ->
    #{lat => maps:get(lat, D, undefined),
      lon => maps:get(lon, D, undefined)};
updates(#packet{type = name, data = D}) ->
    #{long_name => maps:get(long_name, D, undefined),
      short_name => maps:get(short_name, D, undefined)};
updates(#packet{}) ->
    #{}.

%% The JSON published on mesh/rx.
to_map(#packet{} = P, Vias) ->
    Base =
        #{net => P#packet.net,
          from => P#packet.from,
          from_name => lora_mesh_registry:name_of(
                         P#packet.net,
                         P#packet.from),
          to => P#packet.to,
          id => P#packet.id,
          type => P#packet.type,
          time => erlang:system_time(second),
          via => [via_map(V) || V <- Vias]},
    maps:merge(Base, P#packet.data).

via_map(#via{gateway = G, rssi = R, snr = S}) ->
    #{gateway => G,
      rssi => null_if_undef(R),
      snr => null_if_undef(S)}.

null_if_undef(undefined) ->
    null;
null_if_undef(V) ->
    V.

log(#packet{type = text, net = Net, from = F, data = D}, Vias) ->
    logger:notice(
      "~s ~s: ~ts   (heard by ~s)",
      [Net,
       lora_mesh_registry:name_of(Net, F),
       maps:get(text, D, <<>>),
       gateways(Vias)]);
log(#packet{type = Type, net = Net, from = F}, Vias) ->
    logger:info(
      "~s ~s: ~s   (heard by ~s)",
      [Net,
       lora_mesh_registry:name_of(Net, F),
       Type,
       gateways(Vias)]).

gateways(Vias) ->
    lists:join(
      "+",
      [atom_to_list(V#via.gateway) || V <- Vias]).
