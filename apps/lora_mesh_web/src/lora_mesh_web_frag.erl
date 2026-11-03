%% lora_mesh_web_frag -- HTML fragments for the dashboard (Yaws appmod).
%%
%% Every route returns a FRAGMENT built with ehtml; htmx swaps it into
%% the page (priv/www/index.html).  Contract with the page:
%%
%%   GET  /frag/stats          -> contents of #stats      (every 2s)
%%   GET  /frag/gateways       -> contents of #gateways   (every 2s)
%%   GET  /frag/nodes          -> <tr>s of #nodes         (every 2s)
%%   GET  /frag/feed?all=on    -> <li>s of #feed          (every 2s)
%%   GET  /frag/to?net=...     -> <option>s for the To: select
%%   POST /frag/send           -> a one-line status in #send-status
%%
%% All data comes from lora_mesh_web_state, i.e. from MQTT.

-module(lora_mesh_web_frag).

-include_lib("yaws/include/yaws_api.hrl").

-export([out/1]).

out(Arg) ->
    Method = (Arg#arg.req)#http_request.method,
    Path = string:tokens(appmoddata(Arg), "/"),
    try
        [{header, {content_type, "text/html; charset=utf-8"}}
         | as_list(route(Method, Path, Arg))]
    catch
        C:R:S ->
            logger:error("web ~p ~p: ~p:~p ~p", [Method, Path, C, R, S]),
            [{status, 500},
             {html, "server error"}]
    end.

%%====================================================================
%% Routes
%%====================================================================

route('GET', ["stats"], _Arg) ->
    Stats = lora_mesh_web_state:stats(),
    Up = lora_mesh_web_state:broker_connected(),
    {ehtml,
     [{span,
       [{class, case Up of
                    true -> "pill ok";
                    false -> "pill bad"
                end}],
       case Up of
           true -> "broker connected";
           false -> "broker DOWN"
       end},
      stat("nodes", length(lora_mesh_web_state:nodes())),
      stat("packets", maps:get(rx, Stats, 0)),
      stat("merged", maps:get(merged, Stats, 0)),
      stat("sent", maps:get(tx, Stats, 0)),
      stat("time", clock(erlang:system_time(second)))]};

route('GET', ["gateways"], _Arg) ->
    case lora_mesh_web_state:gateways() of
        [] ->
            {ehtml, {p, [{class, "muted"}], "No gateways reported yet."}};
        Gws ->
            {ehtml, [gateway(G) || G <- Gws]}
    end;

route('GET', ["nodes"], _Arg) ->
    case lora_mesh_web_state:nodes() of
        [] ->
            {ehtml,
             {tr, [],
              {td, [{colspan, "7"}, {class, "muted"}],
               "Waiting for mesh/node/# ..."}}};
        Nodes ->
            Now = erlang:system_time(second),
            {ehtml, [node_row(N, Now) || N <- Nodes]}
    end;

route('GET', ["feed"], Arg) ->
    All = yaws_api:queryvar(Arg, "all") =:= {ok, "on"},
    Entries = [E || E <- lora_mesh_web_state:feed(),
                    All orelse not is_telemetry(E)],
    case Entries of
        [] ->
            {ehtml, {li, [{class, "muted"}], "Nothing yet."}};
        _ ->
            {ehtml, [feed_item(E) || E <- lists:sublist(Entries, 40)]}
    end;

route('GET', ["to"], Arg) ->
    Net = case yaws_api:queryvar(Arg, "net") of
              {ok, N} -> list_to_binary(N);
              undefined -> <<"meshtastic">>
          end,
    Opts =
        [{option, [{value, "^all"}], everyone(Net)}
         | [{option,
             [{value, esc(get(<<"id">>, N))}],
             [esc(name(N)), " (", esc(get(<<"id">>, N)), ")"]}
            || N <- lora_mesh_web_state:nodes(),
               get(<<"net">>, N) =:= Net]],
    {ehtml, Opts};

route('POST', ["send"], Arg) ->
    P = fun(K) ->
                case yaws_api:postvar(Arg, K) of
                    {ok, V} -> string:trim(list_to_binary(V));
                    undefined -> <<>>
                end
        end,
    Net = P("net"),
    To = P("to"),
    Text = P("text"),
    Via = P("via"),
    Result =
        case Text of
            <<>> -> {error, "type a message first"};
            _ -> lora_mesh_web_state:send(Net, To, Text, Via)
        end,
    {ehtml,
     case Result of
         ok ->
             {span, [{class, "ok-text"}],
              ["Published on mesh/tx ", {small, [], "(see the feed)"}]};
         {error, broker_down} ->
             {span, [{class, "bad-text"}], "MQTT broker is down"};
         {error, Msg} ->
             {span, [{class, "bad-text"}], Msg}
     end};

route(_, _, _) ->
    [{status, 404},
     {html, "not found"}].

%%====================================================================
%% Pieces
%%====================================================================

stat(Label, Value) ->
    {span, [{class, "stat"}],
     [Label, " ", {b, [], to_text(Value)}]}.

gateway(G) ->
    Up = get(<<"connected">>, G) =:= true,
    {'div',
     [{class, case Up of
                  true -> "gw up";
                  false -> "gw down"
              end}],
     [{span, [{class, "dot"}], []},
      {b, [], esc(get(<<"name">>, G))},
      {span, [{class, "net " ++ net_class(G)}], short_net(G)},
      {span, [{class, "muted"}],
       case Up of
           true -> "connected";
           false -> "offline"
       end}]}.

node_row(N, Now) ->
    Bat = get(<<"battery">>, N),
    {tr, [],
     [{td, [], {span, [{class, "net " ++ net_class(N)}], short_net(N)}},
      {td, [],
       [{b, [], esc(name(N))},
        {br, []},
        {span, [{class, "mono muted"}], esc(get(<<"id">>, N))}]},
      {td, [{class, "batt"}], battery(Bat)},
      {td, [], position(get(<<"lat">>, N), get(<<"lon">>, N))},
      {td, [{class, "mono"}], ago(get(<<"last_heard">>, N), Now)},
      {td, [], [chip(G) || G <- get(<<"heard_by">>, N, [])]},
      {td, [{class, "mono num"}], to_text(get(<<"packets">>, N, 0))}]}.

battery(null) ->
    {span, [{class, "muted"}], <<"–"/utf8>>};
battery(B) when is_integer(B) ->
    Class = if
                B < 20 -> "bar-fill low";
                B < 50 -> "bar-fill mid";
                true -> "bar-fill"
            end,
    [{'div', [{class, "bar"}],
      {'div', [{class, Class},
               {style, io_lib:format("width:~p%", [min(100, B)])}],
       []}},
     {span, [{class, "mono small"}], [integer_to_list(B), "%"]}].

position(Lat, Lon) when is_number(Lat), is_number(Lon) ->
    Url = io_lib:format(
            "https://www.openstreetmap.org/?mlat=~.5f&mlon=~.5f#map=15/~.5f/~.5f",
            [float(Lat), float(Lon), float(Lat), float(Lon)]),
    {a, [{href, Url},
         {target, "_blank"},
         {rel, "noopener"},
         {class, "mono small"}],
     io_lib:format("~.4f, ~.4f", [float(Lat), float(Lon)])};
position(_, _) ->
    {span, [{class, "muted"}], <<"–"/utf8>>}.

feed_item(#{kind := rx} = E) ->
    Type = get(<<"type">>, E),
    {li, [{class, "rx " ++ binary_to_list(Type)}],
     [{span, [{class, "t mono"}], clock(get(<<"time">>, E))},
      {span, [{class, "net " ++ net_class(E)}], short_net(E)},
      {span, [{class, "who"}], esc(get(<<"from_name">>, E))},
      {span, [{class, "what"}], what(Type, E)},
      {span, [{class, "vias"}],
       [via(V) || V <- get(<<"via">>, E, [])]}]};
feed_item(#{kind := tx} = E) ->
    {li, [{class, "tx"}],
     [{span, [{class, "t mono"}], clock(get(<<"time">>, E))},
      {span, [{class, "net " ++ net_class(E)}], short_net(E)},
      {span, [{class, "who"}], [<<"→ "/utf8>>, esc(to_name(E))]},
      {span, [{class, "what"}],
       case get(<<"raw">>, E) of
           null -> [<<"“"/utf8>>, esc(get(<<"text">>, E)), <<"”"/utf8>>];
           Raw -> {span, [{class, "mono"}], esc(Raw)}
       end},
      {span, [{class, "vias muted"}], "mesh/tx"}]};
feed_item(#{kind := result} = E) ->
    Ok = get(<<"ok">>, E) =:= true,
    {li, [{class, case Ok of
                      true -> "result";
                      false -> "result bad"
                  end}],
     [{span, [{class, "t mono"}], clock(get(<<"time">>, E))},
      {span, [{class, "what"}],
       case Ok of
           true ->
               [<<"✓ gateway "/utf8>>,
                {b, [], esc(get(<<"gateway">>, E))},
                " put it on air"];
           false ->
               [<<"✗ rejected: "/utf8>>,
                esc(get(<<"error">>, E))]
       end}]}.

what(<<"text">>, E) ->
    {span, [{class, "text"}], [<<"“"/utf8>>, esc(get(<<"text">>, E)), <<"”"/utf8>>]};
what(<<"battery">>, E) ->
    ["battery ", to_text(get(<<"battery">>, E)), "%",
     case get(<<"voltage">>, E) of
         null -> "";
         V -> [" (", to_text(V), " V)"]
     end];
what(<<"position">>, E) ->
    ["position ", position(get(<<"lat">>, E), get(<<"lon">>, E))];
what(<<"name">>, E) ->
    ["is ", {b, [], esc(get(<<"long_name">>, E))},
     case get(<<"short_name">>, E) of
         null -> "";
         S -> [" (", esc(S), ")"]
     end];
what(Type, _E) ->
    esc(Type).

via(V) ->
    Rssi = case get(<<"rssi">>, V) of
               null -> "";
               R -> [" ", to_text(R), " dBm"]
           end,
    {span, [{class, "chip"}], [esc(get(<<"gateway">>, V)), Rssi]}.

chip(G) ->
    {span, [{class, "chip"}], esc(G)}.

is_telemetry(#{kind := rx} = E) ->
    get(<<"type">>, E) =/= <<"text">>;
is_telemetry(_) ->
    false.

%%====================================================================
%% Helpers
%%====================================================================

get(K, M) ->
    get(K, M, null).

get(K, M, D) ->
    maps:get(K, M, D).

name(N) ->
    case get(<<"long_name">>, N) of
        null -> get(<<"id">>, N);
        Name -> Name
    end.

to_name(E) ->
    To = get(<<"to">>, E, <<"^all">>),
    Net = get(<<"net">>, E, <<"meshtastic">>),
    case To of
        <<"^all">> -> everyone(Net);
        _ ->
            case [name(N) || N <- lora_mesh_web_state:nodes(),
                             get(<<"id">>, N) =:= To,
                             get(<<"net">>, N) =:= Net] of
                [Name | _] -> Name;
                [] -> To
            end
    end.

everyone(<<"meshcore">>) -> <<"everyone (channel 0)">>;
everyone(_) -> <<"everyone (^all)">>.

net_class(M) ->
    case get(<<"net">>, M) of
        <<"meshcore">> -> "mc";
        _ -> "mt"
    end.

short_net(M) ->
    case get(<<"net">>, M) of
        <<"meshcore">> -> "MeshCore";
        _ -> "Meshtastic"
    end.

clock(null) ->
    "--:--:--";
clock(T) when is_integer(T) ->
    {_, {H, M, S}} = calendar:system_time_to_local_time(T, second),
    io_lib:format("~2..0w:~2..0w:~2..0w", [H, M, S]).

ago(null, _Now) ->
    "never";
ago(T, Now) ->
    D = max(0, Now - T),
    if
        D < 60 -> [integer_to_list(D), "s ago"];
        D < 3600 -> [integer_to_list(D div 60), "m ago"];
        true -> [integer_to_list(D div 3600), "h ago"]
    end.

%% Everything that came from MQTT is untrusted: escape it.
esc(null) ->
    "";
esc(B) when is_binary(B) ->
    yaws_api:htmlize(B);
esc(A) when is_atom(A) ->
    atom_to_list(A);
esc(X) ->
    yaws_api:htmlize(to_text(X)).

to_text(null) -> <<"–"/utf8>>;
to_text(I) when is_integer(I) -> integer_to_list(I);
to_text(F) when is_float(F) -> io_lib:format("~.2f", [F]);
to_text(B) when is_binary(B) -> esc(B);
to_text(L) when is_list(L) -> L.

appmoddata(Arg) ->
    case Arg#arg.appmoddata of
        undefined -> "";
        D -> D
    end.

as_list(L) when is_list(L) -> L;
as_list(T) -> [T].
