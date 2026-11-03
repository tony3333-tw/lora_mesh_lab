-module(lora_mesh_core_app).
-behaviour(application).

-export([start/2,
         stop/1]).

start(_Type, _Args) ->
    lora_mesh_core_sup:start_link().

stop(_State) ->
    ok.
