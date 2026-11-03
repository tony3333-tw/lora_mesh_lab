-module(lora_mesh_core_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link(
      {local, ?MODULE},
      ?MODULE,
      []).

%% Start order:
%%   registry   first: owns the ETS tables everyone else reads
%%              (its publishes to the connector are casts, so it does
%%              not need the connector to be up yet)
%%   connector  then:  on (re)connect it republishes the registry
%%   router     last:  bridges (other apps) send to it
init([]) ->
    Flags =
        #{strategy => one_for_one,
          intensity => 10,
          period => 10},
    Children =
        [worker(lora_mesh_registry),
         worker(lora_mesh_connector_mqtt),
         worker(lora_mesh_router)],
    {ok, {Flags, Children}}.

worker(Mod) ->
    #{id => Mod,
      start => {Mod, start_link, []},
      restart => permanent,
      type => worker}.
