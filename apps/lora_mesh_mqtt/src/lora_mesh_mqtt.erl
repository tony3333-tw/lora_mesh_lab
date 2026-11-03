%% Minimal MQTT 3.1.1 client: CONNECT, PUBLISH (QoS 0, retain),
%% SUBSCRIBE, PINGREQ.  Enough for lora_mesh; small enough to read.
%%
%% The owner process receives:
%%     {mqtt, Pid, connected}
%%     {mqtt, Pid, disconnected}
%%     {mqtt, Pid, publish, Topic :: binary(), Payload :: binary()}
%%
%% If the broker is down, the client keeps retrying every
%% reconnect_ms, so start order of broker / Erlang does not matter.
%% Subscriptions are remembered and re-sent after each reconnect.

-module(lora_mesh_mqtt).
-behaviour(gen_server).

-export([start_link/1,
         publish/3,
         publish/4,
         subscribe/2,
         is_connected/1]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2,
         terminate/2]).

%% exported for tests
-export([encode/1,
         parse/1]).

-define(PING_SLACK, 1000).

-record(st,
        {owner        :: pid(),
         host         :: string(),
         port         :: inet:port_number(),
         client_id    :: binary(),
         keepalive    :: pos_integer(),     % seconds
         reconnect_ms :: pos_integer(),
         sock         :: gen_tcp:socket() | undefined,
         connected = false :: boolean(),
         buf = <<>>   :: binary(),
         subs = []    :: [binary()],
         next_id = 1  :: 1..65535}).

%%====================================================================
%% API
%%====================================================================

%% Opts: #{host, port, client_id, keepalive, reconnect_ms, owner}
start_link(Opts) ->
    Owner = maps:get(owner, Opts, self()),
    gen_server:start_link(
      ?MODULE,
      Opts#{owner => Owner},
      []).

publish(Pid, Topic, Payload) ->
    publish(Pid, Topic, Payload, #{}).

%% Opts: #{retain => boolean()}.  Dropped silently while disconnected
%% (QoS 0 semantics: "at most once").
publish(Pid, Topic, Payload, Opts) ->
    gen_server:cast(
      Pid,
      {publish,
       iolist_to_binary(Topic),
       iolist_to_binary(Payload),
       maps:get(retain, Opts, false)}).

subscribe(Pid, Topics) ->
    gen_server:cast(
      Pid,
      {subscribe,
       [iolist_to_binary(T) || T <- Topics]}).

is_connected(Pid) ->
    gen_server:call(Pid, is_connected).

%%====================================================================
%% gen_server
%%====================================================================

init(Opts) ->
    ClientId =
        iolist_to_binary(
          maps:get(
            client_id,
            Opts,
            "lora_mesh_" ++ integer_to_list(erlang:unique_integer([positive])))),
    St = #st{owner = maps:get(owner, Opts),
             host = maps:get(host, Opts, "127.0.0.1"),
             port = maps:get(port, Opts, 1883),
             client_id = ClientId,
             keepalive = maps:get(keepalive, Opts, 30),
             reconnect_ms = maps:get(reconnect_ms, Opts, 3000)},
    self() ! connect,
    {ok, St}.

handle_call(is_connected, _From, St) ->
    {reply, St#st.connected, St};
handle_call(_Msg, _From, St) ->
    {reply, {error, unknown_call}, St}.

handle_cast({publish, Topic, Payload, Retain}, St) ->
    send_if_connected(
      {publish, Topic, Payload, Retain},
      St),
    {noreply, St};
handle_cast({subscribe, Topics}, #st{subs = Subs} = St0) ->
    New = [T || T <- Topics, not lists:member(T, Subs)],
    St1 = St0#st{subs = Subs ++ New},
    St2 = case {St1#st.connected, New} of
              {true, [_ | _]} ->
                  send_subscribe(New, St1);
              _ ->
                  St1
          end,
    {noreply, St2}.

handle_info(connect, St) ->
    {noreply, do_connect(St)};

handle_info({tcp, Sock, Data}, #st{sock = Sock, buf = Buf} = St0) ->
    ok = inet:setopts(Sock, [{active, once}]),
    St1 = handle_bytes(<<Buf/binary, Data/binary>>, St0),
    {noreply, St1};

handle_info({tcp_closed, Sock}, #st{sock = Sock} = St) ->
    {noreply, lost(tcp_closed, St)};
handle_info({tcp_error, Sock, Reason}, #st{sock = Sock} = St) ->
    {noreply, lost(Reason, St)};

handle_info(ping, #st{connected = true} = St) ->
    send(pingreq, St),
    schedule_ping(St),
    {noreply, St};
handle_info(ping, St) ->
    {noreply, St};

handle_info(_Msg, St) ->
    {noreply, St}.

terminate(_Reason, #st{sock = undefined}) ->
    ok;
terminate(_Reason, St) ->
    send(disconnect, St),
    gen_tcp:close(St#st.sock),
    ok.

%%====================================================================
%% Connection handling
%%====================================================================

do_connect(St) ->
    Opts = [binary,
            {active, once},
            {packet, raw},
            {nodelay, true}],
    case gen_tcp:connect(St#st.host, St#st.port, Opts, 5000) of
        {ok, Sock} ->
            St1 = St#st{sock = Sock, buf = <<>>},
            send(
              {connect, St#st.client_id, St#st.keepalive},
              St1),
            St1;
        {error, _Reason} ->
            erlang:send_after(St#st.reconnect_ms, self(), connect),
            St
    end.

lost(Reason, St) ->
    case St#st.connected of
        true ->
            logger:warning(
              "mqtt ~s: connection lost (~p), retrying",
              [St#st.client_id, Reason]),
            St#st.owner ! {mqtt, self(), disconnected};
        false ->
            ok
    end,
    catch gen_tcp:close(St#st.sock),
    erlang:send_after(St#st.reconnect_ms, self(), connect),
    St#st{sock = undefined, connected = false, buf = <<>>}.

handle_bytes(Bin, St) ->
    case parse(Bin) of
        {ok, Packet, Rest} ->
            St1 = handle_packet(Packet, St),
            handle_bytes(Rest, St1);
        more ->
            St#st{buf = Bin}
    end.

handle_packet({connack, 0}, St) ->
    logger:info(
      "mqtt ~s: connected to ~s:~p",
      [St#st.client_id, St#st.host, St#st.port]),
    St1 = St#st{connected = true},
    St2 = case St1#st.subs of
              [] -> St1;
              Subs -> send_subscribe(Subs, St1)
          end,
    schedule_ping(St2),
    St2#st.owner ! {mqtt, self(), connected},
    St2;
handle_packet({connack, Code}, St) ->
    logger:error(
      "mqtt ~s: broker refused connection, code ~p",
      [St#st.client_id, Code]),
    lost({connack, Code}, St);
handle_packet({publish, Topic, Payload, PacketId}, St) ->
    case PacketId of
        undefined -> ok;
        _ -> send({puback, PacketId}, St)
    end,
    St#st.owner ! {mqtt, self(), publish, Topic, Payload},
    St;
handle_packet(_Other, St) ->
    %% suback, pingresp, puback: nothing to do
    St.

send_subscribe(Topics, #st{next_id = Id} = St) ->
    send({subscribe, Id, Topics}, St),
    St#st{next_id = (Id rem 65535) + 1}.

send_if_connected(Packet, #st{connected = true} = St) ->
    send(Packet, St);
send_if_connected(_Packet, _St) ->
    ok.

send(Packet, #st{sock = Sock}) ->
    gen_tcp:send(Sock, encode(Packet)).

schedule_ping(#st{keepalive = K}) ->
    erlang:send_after(K * 1000 - ?PING_SLACK, self(), ping).

%%====================================================================
%% Encoding (client -> broker)
%%====================================================================

encode({connect, ClientId, KeepAlive}) ->
    Var = <<(str(<<"MQTT">>))/binary,
            4,                 % protocol level 3.1.1
            2#00000010,        % flags: clean session
            KeepAlive:16>>,
    fixed(16#10, [Var, str(ClientId)]);
encode({publish, Topic, Payload, Retain}) ->
    R = case Retain of
            true -> 1;
            false -> 0
        end,
    fixed(16#30 bor R, [str(Topic), Payload]);
encode({puback, Id}) ->
    fixed(16#40, [<<Id:16>>]);
encode({subscribe, Id, Topics}) ->
    Body = [[str(T), 0] || T <- Topics],   % QoS 0 each
    fixed(16#82, [<<Id:16>>, Body]);
encode(pingreq) ->
    <<16#C0, 0>>;
encode(disconnect) ->
    <<16#E0, 0>>.

fixed(Type, Body) ->
    Bin = iolist_to_binary(Body),
    [Type, varint(byte_size(Bin)), Bin].

str(Bin) ->
    <<(byte_size(Bin)):16, Bin/binary>>.

varint(N) when N < 128 ->
    <<N>>;
varint(N) ->
    <<(128 bor (N band 127)), (varint(N bsr 7))/binary>>.

%%====================================================================
%% Parsing (broker -> client)
%%====================================================================

parse(<<Header, Rest/binary>>) ->
    case remaining_length(Rest, 0, 1) of
        {ok, Len, Rest1} when byte_size(Rest1) >= Len ->
            <<Body:Len/binary, Rest2/binary>> = Rest1,
            {ok, decode(Header, Body), Rest2};
        _ ->
            more
    end;
parse(<<>>) ->
    more.

remaining_length(<<B, Rest/binary>>, Acc, Mul) when Mul =< 128 * 128 * 128 ->
    Acc1 = Acc + (B band 127) * Mul,
    case B band 128 of
        0 -> {ok, Acc1, Rest};
        _ -> remaining_length(Rest, Acc1, Mul * 128)
    end;
remaining_length(_, _, _) ->
    more.

decode(16#20, <<_Flags, Code>>) ->
    {connack, Code};
decode(H, Body) when H band 16#F0 =:= 16#30 ->
    Qos = (H bsr 1) band 3,
    <<TLen:16, Topic:TLen/binary, Rest/binary>> = Body,
    case Qos of
        0 ->
            {publish, Topic, Rest, undefined};
        _ ->
            <<Id:16, Payload/binary>> = Rest,
            {publish, Topic, Payload, Id}
    end;
decode(16#90, _Body) ->
    suback;
decode(16#D0, _Body) ->
    pingresp;
decode(H, Body) ->
    {unknown, H, Body}.
