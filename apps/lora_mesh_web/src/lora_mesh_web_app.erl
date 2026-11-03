-module(lora_mesh_web_app).
-behaviour(application).

-export([start/2,
         stop/1]).

start(_Type, _Args) ->
    {ok, Sup} = lora_mesh_web_sup:start_link(),
    ok = start_yaws(),
    {ok, Sup}.

stop(_State) ->
    ok.

%% Yaws embedded: no yaws.conf; all settings here.
start_yaws() ->
    Port = application:get_env(lora_mesh_web, port, 8080),
    Priv = code:priv_dir(lora_mesh_web),
    Docroot = filename:join(Priv, "www"),
    LogDir = filename:join(Priv, "log"),
    ok = filelib:ensure_dir(filename:join(LogDir, "x")),
    SConf =
        [{port, Port},
         {servername, "lora_mesh_web"},
         {listen, {0, 0, 0, 0}},
         {docroot, Docroot},
         %% every request under /frag/... goes to lora_mesh_web_frag:out/1
         {appmods, [{"/frag", lora_mesh_web_frag}]}],
    GConf =
        [{id, "lora_mesh_web"},
         {logdir, LogDir}],
    ok = yaws:start_embedded(Docroot, SConf, GConf, "lora_mesh_web"),
    logger:notice("lora_mesh_web: open http://localhost:~p/", [Port]),
    ok.
