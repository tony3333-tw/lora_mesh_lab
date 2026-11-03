%% Meshtastic TCP API codec.
%%
%% FRAMING is the real Meshtastic stream protocol:
%%
%%     0x94 0xC3 <len:16 big-endian> <payload>
%%
%% PAYLOAD: on a real board this is a protobuf FromRadio / ToRadio.
%% In this demo it is JSON with the SAME field names protobuf uses
%% (my_info.my_node_num, packet.decoded.portnum, rx_rssi, ...), so the
%% rest of the code already speaks "Meshtastic".  To talk to a real
%% Heltec, replace decode_payload/1 and encode_payload/1 with protobuf
%% (e.g. gpb + meshtastic/protobufs); nothing else has to change.

-module(lora_mesh_meshtastic_codec).

-export([frame/1,
         unframe/1,
         encode_payload/1,
         decode_payload/1,
         node_id/1,
         node_num/1,
         broadcast/0]).

-define(START1, 16#94).
-define(START2, 16#C3).
-define(MAX_LEN, 512).
-define(BROADCAST, 16#FFFFFFFF).

%%--------------------------------------------------------------------
%% Framing
%%--------------------------------------------------------------------

frame(Map) ->
    Bin = encode_payload(Map),
    [<<?START1, ?START2, (byte_size(Bin)):16>>, Bin].

%% -> {[Map], Rest}.  Bytes before a start marker are skipped
%% (a real board also prints debug text on the same stream).
unframe(Bin) ->
    unframe(Bin, []).

unframe(<<?START1, ?START2, Len:16, Rest/binary>> = All, Acc) ->
    case Len > ?MAX_LEN of
        true ->
            %% corrupt length: skip the marker and resync
            <<_, Tail/binary>> = All,
            unframe(Tail, Acc);
        false when byte_size(Rest) >= Len ->
            <<Payload:Len/binary, Tail/binary>> = Rest,
            unframe(Tail, [decode_payload(Payload) | Acc]);
        false ->
            {lists:reverse(Acc), All}
    end;
unframe(<<?START1>> = Partial, Acc) ->
    {lists:reverse(Acc), Partial};
unframe(<<?START1, ?START2, _/binary>> = Partial, Acc) ->
    %% header not complete yet
    {lists:reverse(Acc), Partial};
unframe(<<_, Rest/binary>>, Acc) ->
    unframe(Rest, Acc);
unframe(<<>>, Acc) ->
    {lists:reverse(Acc), <<>>}.

%%--------------------------------------------------------------------
%% Payload (JSON stand-in for protobuf)
%%--------------------------------------------------------------------

encode_payload(Map) ->
    iolist_to_binary(json:encode(Map)).

decode_payload(Bin) ->
    try
        json:decode(Bin)
    catch
        _:_ ->
            {bad_payload, Bin}
    end.

%%--------------------------------------------------------------------
%% Node ids: 32-bit number <-> "!a1b2c3d4"
%%--------------------------------------------------------------------

node_id(Num) when is_integer(Num) ->
    iolist_to_binary(
      io_lib:format("!~8.16.0b", [Num])).

node_num(<<"^all">>) ->
    ?BROADCAST;
node_num(<<"!", Hex/binary>>) ->
    binary_to_integer(Hex, 16);
node_num(Num) when is_integer(Num) ->
    Num.

broadcast() ->
    ?BROADCAST.
