-module(lora_mesh_meshcore_app).
-behaviour(application).

-export([start/2,
         stop/1]).

start(_Type, _Args) ->
    lora_mesh_meshcore_sup:start_link().

stop(_State) ->
    ok.
