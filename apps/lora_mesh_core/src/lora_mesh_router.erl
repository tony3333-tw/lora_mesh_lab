%% lora_mesh_router -- merge copies of the same packet.
%%
%% Two gateways (home, hill) often hear the same radio packet.  A packet
%% is "the same" when it has the same network + sender + packet id.
%%
%%   first copy   -> start a merge window (merge_ms, default 300 ms)
%%   more copies  -> just add the gateway to the 'via' list
%%   window ends  -> hand ONE packet + all vias to lora_mesh_handler
%%   late copies  -> (after the window, within seen_ms) dropped
%%
%% Analogy: two people at different windows hear the same announcement;
%% the router writes it down once and notes who heard it.

-module(lora_mesh_router).
-behaviour(gen_server).

-include("lora_mesh.hrl").

-export([start_link/0,
         in/1,
         stats/0]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-define(CLEANUP_MS, 10000).

-record(st,
        {merge_ms :: pos_integer(),
         seen_ms  :: pos_integer(),
         %% Key => {FirstPacket, [#via{}]}
         pending = #{} :: map(),
         %% Key => expiry (ms)
         seen = #{}    :: map(),
         stats = #{unique => 0,
                   merged => 0,
                   late => 0} :: map()}).

%%====================================================================
%% API
%%====================================================================

start_link() ->
    gen_server:start_link(
      {local, ?MODULE},
      ?MODULE,
      [],
      []).

%% Called by every bridge for every packet it hears.
in(#packet{} = P) ->
    gen_server:cast(?MODULE, {in, P}).

%% #{unique, merged, late}
stats() ->
    gen_server:call(?MODULE, stats).

%%====================================================================
%% gen_server
%%====================================================================

init([]) ->
    erlang:send_after(?CLEANUP_MS, self(), cleanup),
    {ok,
     #st{merge_ms = env(merge_ms, 300),
         seen_ms = env(seen_ms, 60000)}}.

handle_call(stats, _From, St) ->
    {reply, St#st.stats, St}.

handle_cast({in, P}, St) ->
    {noreply, in_packet(P, St)}.

handle_info({flush, Key}, St) ->
    {noreply, flush(Key, St)};
handle_info(cleanup, #st{seen = Seen} = St) ->
    Now = now_ms(),
    erlang:send_after(?CLEANUP_MS, self(), cleanup),
    {noreply,
     St#st{seen = maps:filter(
                    fun(_K, Exp) -> Exp > Now end,
                    Seen)}};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% Internals
%%====================================================================

in_packet(P, #st{pending = Pend, seen = Seen} = St) ->
    Key = key(P),
    Via = #via{gateway = P#packet.gateway,
               rssi = P#packet.rssi,
               snr = P#packet.snr},
    case {maps:find(Key, Pend), maps:is_key(Key, Seen)} of
        {{ok, {First, Vias}}, _} ->
            %% another copy inside the window: remember who heard it
            Pend1 = Pend#{Key => {First, add_via(Via, Vias)}},
            St#st{pending = Pend1,
                  stats = bump(merged, St#st.stats)};
        {error, true} ->
            %% copy arriving after the window closed
            logger:debug(
              "router: late copy ~p via ~p dropped",
              [Key, P#packet.gateway]),
            St#st{stats = bump(late, St#st.stats)};
        {error, false} ->
            erlang:send_after(St#st.merge_ms, self(), {flush, Key}),
            St#st{pending = Pend#{Key => {P, [Via]}}}
    end.

flush(Key, #st{pending = Pend, seen = Seen} = St) ->
    case maps:take(Key, Pend) of
        {{P, Vias}, Pend1} ->
            %% best signal first
            Sorted = lists:sort(
                       fun(A, B) -> rssi(A) >= rssi(B) end,
                       Vias),
            lora_mesh_handler:handle(P, Sorted),
            St#st{pending = Pend1,
                  seen = Seen#{Key => now_ms() + St#st.seen_ms},
                  stats = bump(unique, St#st.stats)};
        error ->
            St
    end.

key(#packet{net = Net, from = From, id = Id}) ->
    {Net, From, Id}.

%% the same gateway can deliver a copy twice (e.g. rebroadcast);
%% keep one entry per gateway
add_via(#via{gateway = G} = V, Vias) ->
    lists:keystore(G, #via.gateway, Vias, V).

rssi(#via{rssi = undefined}) ->
    -999;
rssi(#via{rssi = R}) ->
    R.

bump(K, Stats) ->
    maps:update_with(K, fun(N) -> N + 1 end, 1, Stats).

now_ms() ->
    erlang:monotonic_time(millisecond).

env(K, D) ->
    application:get_env(lora_mesh_core, K, D).
