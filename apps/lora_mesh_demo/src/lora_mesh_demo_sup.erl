-module(lora_mesh_demo_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link(
      {local, ?MODULE},
      ?MODULE,
      []).

%% Boards first (they are TCP servers the bridges connect to),
%% then the "radio air" generators that feed them.
init([]) ->
    Flags =
        #{strategy => one_for_one,
          intensity => 10,
          period => 10},
    MtBoards =
        [board(Name, meshtastic, Port, #{num => Num,
                                         long_name => Long,
                                         short_name => Short})
         || {Name, Port, Num, Long, Short} <- env(meshtastic_boards)],
    McBoards =
        [board(Name, meshcore, Port, #{public_key => Key,
                                       long_name => Long})
         || {Name, Port, Key, Long} <- env(meshcore_boards)],
    Air =
        [worker(lora_mesh_demo_meshtastic),
         worker(lora_mesh_demo_meshcore)],
    {ok, {Flags, MtBoards ++ McBoards ++ Air}}.

board(Name, Net, Port, Self) ->
    #{id => {board, Name},
      start => {lora_mesh_fake_board, start_link, [Name, Net, Port, Self]},
      restart => permanent,
      type => worker}.

worker(Mod) ->
    #{id => Mod,
      start => {Mod, start_link, []},
      restart => permanent,
      type => worker}.

env(K) ->
    application:get_env(lora_mesh_demo, K, []).
