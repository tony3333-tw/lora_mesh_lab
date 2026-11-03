-module(lora_mesh_web_sup).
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
    State =
        #{id => lora_mesh_web_state,
          start => {lora_mesh_web_state, start_link, []},
          restart => permanent,
          type => worker},
    {ok, {Flags, [State]}}.
