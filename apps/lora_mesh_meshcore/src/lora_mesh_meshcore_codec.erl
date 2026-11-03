%% MeshCore companion protocol codec.
%%
%% FRAMING is the real MeshCore companion stream framing:
%%
%%     radio -> app :  '>' <len:16 little-endian> <payload>
%%     app -> radio :  '<' <len:16 little-endian> <payload>
%%
%% PAYLOAD: a real radio sends binary command/response codes
%% (CMD_APP_START, RESP_CODE_CONTACT_MSG_RECV_V3, PUSH_CODE_ADVERT, ...).
%% In this demo it is JSON tagged with the same names in "code".
%% Replace decode_payload/1 and encode_payload/1 to talk to a real
%% Heltec V4 running MeshCore companion firmware.

-module(lora_mesh_meshcore_codec).

-export([frame/2,
         unframe/2,
         encode_payload/1,
         decode_payload/1,
         short_id/1]).

-define(TO_APP, $>).
-define(TO_RADIO, $<).
-define(MAX_LEN, 512).

%% Dir: to_app | to_radio
frame(Dir, Map) ->
    Bin = encode_payload(Map),
    [<<(marker(Dir)), (byte_size(Bin)):16/little>>, Bin].

%% Parse frames travelling in direction Dir -> {[Map], Rest}
unframe(Dir, Bin) ->
    unframe(marker(Dir), Bin, []).

unframe(M, <<M, Len:16/little, Rest/binary>> = All, Acc) ->
    case Len > ?MAX_LEN of
        true ->
            <<_, Tail/binary>> = All,
            unframe(M, Tail, Acc);
        false when byte_size(Rest) >= Len ->
            <<Payload:Len/binary, Tail/binary>> = Rest,
            unframe(M, Tail, [decode_payload(Payload) | Acc]);
        false ->
            {lists:reverse(Acc), All}
    end;
unframe(M, <<M>> = Partial, Acc) ->
    {lists:reverse(Acc), Partial};
unframe(M, <<M, _>> = Partial, Acc) ->
    {lists:reverse(Acc), Partial};
unframe(M, <<_, Rest/binary>>, Acc) ->
    unframe(M, Rest, Acc);
unframe(_M, <<>>, Acc) ->
    {lists:reverse(Acc), <<>>}.

marker(to_app) -> ?TO_APP;
marker(to_radio) -> ?TO_RADIO.

encode_payload(Map) ->
    iolist_to_binary(json:encode(Map)).

decode_payload(Bin) ->
    try
        json:decode(Bin)
    catch
        _:_ ->
            {bad_payload, Bin}
    end.

%% MeshCore identifies contacts by the first 6 bytes of the public key
%% (12 hex chars).  Full keys from adverts are cut to the same prefix
%% so adverts and messages land on the same node.
short_id(<<Prefix:12/binary, _/binary>>) ->
    string:lowercase(Prefix);
short_id(Hex) when is_binary(Hex) ->
    string:lowercase(Hex).
