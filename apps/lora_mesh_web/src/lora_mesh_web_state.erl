%% lora_mesh_web_state -- what the dashboard knows, built ONLY from MQTT.
%%
%%   mesh/node/#       -> node table      (retained: full list on connect)
%%   mesh/gateway/#    -> gateway table   (retained)
%%   mesh/rx           -> feed + counters
%%   mesh/tx           -> feed (what someone asked to send)
%%   mesh/tx/result    -> feed (did a gateway take it?)
%%
%% The web pages read the ETS tables directly; only this process
%% writes them.  send/4 publishes on mesh/tx, like any other client.

-module(lora_mesh_web_state).
-behaviour(gen_server).

-export([start_link/0,
         nodes/0,
         gateways/0,
         feed/0,
         stats/0,
         broker_connected/0,
         send/4]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-define(NODES, lora_mesh_web_nodes).
-define(GWS, lora_mesh_web_gateways).

-record(st,
        {mqtt         :: pid(),
         prefix       :: binary(),
         connected = false :: boolean(),
         feed = []    :: [map()],      % newest first
         feed_size    :: pos_integer(),
         stats = #{rx => 0,
                   merged => 0,
                   tx => 0} :: map()}).

%%====================================================================
%% API
%%====================================================================

start_link() ->
    gen_server:start_link(
      {local, ?MODULE},
      ?MODULE,
      [],
      []).

%% Lists of maps, as decoded from the JSON (binary keys).
nodes() ->
    [N || {_K, N} <- lists:sort(ets:tab2list(?NODES))].

gateways() ->
    [G || {_K, G} <- lists:sort(ets:tab2list(?GWS))].

feed() ->
    gen_server:call(?MODULE, feed).

stats() ->
    gen_server:call(?MODULE, stats).

broker_connected() ->
    gen_server:call(?MODULE, connected).

%% Publish a send request on mesh/tx.  Via may be <<>> (any gateway).
send(Net, To, Text, Via) ->
    gen_server:call(?MODULE, {send, Net, To, Text, Via}).

%%====================================================================
%% gen_server
%%====================================================================

init([]) ->
    ets:new(?NODES, [named_table, set, protected, {read_concurrency, true}]),
    ets:new(?GWS, [named_table, set, protected, {read_concurrency, true}]),
    Prefix = iolist_to_binary(env(topic_prefix, "mesh")),
    Conf = env(mqtt, #{}),
    {ok, Pid} = lora_mesh_mqtt:start_link(Conf#{owner => self()}),
    lora_mesh_mqtt:subscribe(
      Pid,
      [<<Prefix/binary, "/rx">>,
       <<Prefix/binary, "/node/#">>,
       <<Prefix/binary, "/gateway/#">>,
       <<Prefix/binary, "/tx">>,
       <<Prefix/binary, "/tx/result">>]),
    {ok,
     #st{mqtt = Pid,
         prefix = Prefix,
         feed_size = env(feed_size, 80)}}.

handle_call(feed, _From, St) ->
    {reply, St#st.feed, St};
handle_call(stats, _From, St) ->
    {reply, St#st.stats, St};
handle_call(connected, _From, St) ->
    {reply, St#st.connected, St};
handle_call({send, Net, To, Text, Via}, _From, St) ->
    Req0 = #{<<"net">> => Net,
             <<"to">> => To,
             <<"text">> => Text},
    Req = case Via of
              <<>> -> Req0;
              _ -> Req0#{<<"via">> => Via}
          end,
    case St#st.connected of
        true ->
            lora_mesh_mqtt:publish(
              St#st.mqtt,
              <<(St#st.prefix)/binary, "/tx">>,
              json:encode(Req)),
            {reply, ok, St};
        false ->
            {reply, {error, broker_down}, St}
    end.

handle_cast(_Msg, St) ->
    {noreply, St}.

handle_info({mqtt, _Pid, connected}, St) ->
    {noreply, St#st{connected = true}};
handle_info({mqtt, _Pid, disconnected}, St) ->
    {noreply, St#st{connected = false}};
handle_info({mqtt, _Pid, publish, Topic, Payload}, St) ->
    Rel = strip_prefix(Topic, St#st.prefix),
    St1 =
        try json:decode(Payload) of
            Map when is_map(Map) ->
                on_message(binary:split(Rel, <<"/">>, [global]), Map, St);
            _ ->
                St
        catch
            _:_ ->
                %% not JSON (someone typed into mosquitto_pub): show it
                on_message(binary:split(Rel, <<"/">>, [global]),
                           #{<<"raw">> => Payload},
                           St)
        end,
    {noreply, St1};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% Topics
%%====================================================================

on_message([<<"node">>, Net, Id], Node, St) ->
    ets:insert(?NODES, {{Net, Id}, Node}),
    St;
on_message([<<"gateway">>, Name], Gw, St) ->
    ets:insert(?GWS, {Name, Gw}),
    St;
on_message([<<"rx">>], Rx, St) ->
    Vias = maps:get(<<"via">>, Rx, []),
    S0 = bump(rx, St#st.stats),
    S1 = case length(Vias) > 1 of
             true -> bump(merged, S0);
             false -> S0
         end,
    add_feed(Rx#{kind => rx}, St#st{stats = S1});
on_message([<<"tx">>], Tx, St) ->
    add_feed(Tx#{kind => tx,
                 <<"time">> => erlang:system_time(second)},
             St#st{stats = bump(tx, St#st.stats)});
on_message([<<"tx">>, <<"result">>], Res, St) ->
    add_feed(Res#{kind => result,
                  <<"time">> => erlang:system_time(second)},
             St);
on_message(_Other, _Map, St) ->
    St.

add_feed(Entry, #st{feed = F, feed_size = Max} = St) ->
    St#st{feed = lists:sublist([Entry | F], Max)}.

strip_prefix(Topic, Prefix) ->
    case Topic of
        <<Prefix:(byte_size(Prefix))/binary, $/, Rest/binary>> -> Rest;
        _ -> Topic
    end.

bump(K, M) ->
    maps:update_with(K, fun(V) -> V + 1 end, 1, M).

env(K, D) ->
    application:get_env(lora_mesh_web, K, D).
