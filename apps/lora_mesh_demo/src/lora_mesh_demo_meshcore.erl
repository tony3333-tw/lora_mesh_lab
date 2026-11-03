%% lora_mesh_demo_meshcore -- "events on air" for MeshCore.
%%
%% Contacts send adverts (name + position) and direct messages to the
%% companion radio(s).  MeshCore companions are usually one radio per
%% app, so by default only "roof" exists; add a second board in
%% sys.config to see MeshCore dedup as well.
%%
%%     lora_mesh_demo_meshcore:say("Carol", "ping").

-module(lora_mesh_demo_meshcore).
-behaviour(gen_server).

-export([start_link/0,
         say/2,
         on_air/2,
         pause/0,
         resume/0]).

-export([init/1,
         handle_call/3,
         handle_cast/2,
         handle_info/2]).

-record(contact,
        {key  :: binary(),     % 64 hex chars = 32-byte public key
         name :: binary(),
         lat  :: float(),
         lon  :: float()}).

-record(st,
        {boards :: [atom()],
         contacts :: [#contact{}],
         running = true :: boolean()}).

-define(TEXTS,
        [<<"ping">>,
         <<"repeater check, can you hear me?">>,
         <<"at the trailhead">>,
         <<"MeshCore says hi">>]).

%%====================================================================
%% API
%%====================================================================

start_link() ->
    gen_server:start_link(
      {local, ?MODULE},
      ?MODULE,
      [],
      []).

say(Who, Text) ->
    gen_server:call(
      ?MODULE,
      {say,
       unicode:characters_to_binary(Who),
       unicode:characters_to_binary(Text)}).

%% Our radio transmitted; in this demo nobody else needs to hear it.
on_air(_FromBoard, _Frame) ->
    ok.

pause() ->
    gen_server:call(?MODULE, {running, false}).

resume() ->
    gen_server:call(?MODULE, {running, true}).

%%====================================================================
%% gen_server
%%====================================================================

init([]) ->
    Boards = [B || {B, _, _, _} <- env(meshcore_boards, [])],
    erlang:send_after(2000, self(), announce),
    erlang:send_after(next_ms(), self(), tick),
    {ok, #st{boards = Boards, contacts = contacts()}}.

handle_call({say, Who, Text}, _From, St) ->
    W = string:lowercase(Who),
    case [C || C <- St#st.contacts,
               string:prefix(string:lowercase(C#contact.name), W) =/= nomatch] of
        [C | _] ->
            message(C, Text, St),
            {reply, ok, St};
        [] ->
            {reply,
             {error, {unknown_contact, Who,
                      [C#contact.name || C <- St#st.contacts]}},
             St}
    end;
handle_call({running, R}, _From, St) ->
    {reply, ok, St#st{running = R}}.

handle_cast(_Msg, St) ->
    {noreply, St}.

handle_info(announce, St) ->
    [advert(C, St) || C <- St#st.contacts],
    {noreply, St};
handle_info(tick, St) ->
    erlang:send_after(next_ms() * 2, self(), tick),
    case St#st.running of
        true ->
            C = pick(St#st.contacts),
            case rand:uniform(100) =< 70 of
                true -> message(C, pick(?TEXTS), St);
                false -> advert(C, St)
            end;
        false ->
            ok
    end,
    {noreply, St};
handle_info(_Msg, St) ->
    {noreply, St}.

%%====================================================================
%% Frames (radio -> app, names as in the companion protocol)
%%====================================================================

advert(#contact{key = K, name = N, lat = Lat, lon = Lon}, St) ->
    on_all_boards(
      #{<<"code">> => <<"ADVERT">>,
        <<"public_key">> => K,
        <<"name">> => N,
        <<"lat">> => Lat,
        <<"lon">> => Lon,
        <<"timestamp">> => erlang:system_time(second)},
      St).

message(#contact{key = K}, Text, St) ->
    <<Prefix:12/binary, _/binary>> = K,
    on_all_boards(
      #{<<"code">> => <<"CONTACT_MSG_RECV">>,
        <<"pubkey_prefix">> => Prefix,
        <<"path_len">> => rand:uniform(3) - 1,
        <<"sender_timestamp">> => erlang:system_time(second),
        <<"text">> => Text},
      St).

on_all_boards(Frame, #st{boards = Boards}) ->
    [begin
         Snr = round((4 + rand:uniform() * 8) * 10) / 10,
         timer:apply_after(
           rand:uniform(150),
           lora_mesh_fake_board,
           hear,
           [B, Frame#{<<"snr">> => Snr}])
     end
     || B <- Boards],
    ok.

contacts() ->
    [#contact{key = <<"c4a01e0000aa1111111111111111111111111111111111111111111111111111">>,
              name = <<"Carol Handheld">>,
              lat = 24.1385, lon = 120.6860},
     #contact{key = <<"da7e5e0000bb2222222222222222222222222222222222222222222222222222">>,
              name = <<"Dave Repeater">>,
              lat = 24.1702, lon = 120.6612},
     #contact{key = <<"e41f000000cc3333333333333333333333333333333333333333333333333333">>,
              name = <<"Erin Solar Node">>,
              lat = 24.1550, lon = 120.7105}].

pick(L) ->
    lists:nth(rand:uniform(length(L)), L).

next_ms() ->
    {Lo, Hi} = env(interval_ms, {2500, 6000}),
    Lo + rand:uniform(max(1, Hi - Lo)).

env(K, D) ->
    application:get_env(lora_mesh_demo, K, D).
