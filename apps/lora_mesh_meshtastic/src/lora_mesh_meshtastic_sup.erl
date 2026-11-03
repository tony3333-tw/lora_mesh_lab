-module(lora_mesh_meshtastic_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link(
      {local, ?MODULE},
      ?MODULE,
      []).

init([]) ->
    Flags =
        #{strategy => one_for_one,
          intensity => 10,
          period => 10},
    Gateways = application:get_env(lora_mesh_meshtastic, gateways, []),
    Children =
        [#{id => {lora_mesh_node, Name},
           start => {lora_mesh_node, start_link, [Name, Host, Port]},
           restart => permanent,
           type => worker}
         || {Name, Host, Port} <- Gateways],
    {ok, {Flags, Children}}.
