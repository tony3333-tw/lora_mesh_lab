-module(lora_mesh_demo_app).
-behaviour(application).

-export([start/2,
         stop/1]).

start(_Type, _Args) ->
    lora_mesh_demo_sup:start_link().

stop(_State) ->
    ok.
