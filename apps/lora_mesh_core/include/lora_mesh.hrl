%% Shared records for lora_mesh.  Both bridges (Meshtastic, MeshCore)
%% turn whatever their radio says into a #packet{}; everything after the
%% bridge only ever sees #packet{} and #mesh_node{}.

%% One packet as heard by ONE gateway.
-record(packet,
        {net        :: meshtastic | meshcore,
         from       :: binary(),          % "!a1b2c3d4" or pubkey prefix hex
         to         :: binary(),          % "^all" or a node id
         id         :: integer(),         % packet id (dedup key with from)
         type       :: text | battery | position | name | other,
         data = #{} :: map(),             % type-specific fields
         gateway    :: atom(),            % which bridge heard it: home, hill
         rssi       :: integer() | undefined,
         snr        :: float() | undefined,
         rx_time    :: integer()}).       % erlang:system_time(millisecond)

%% One copy of a packet: who heard it and how well.
-record(via,
        {gateway :: atom(),
         rssi    :: integer() | undefined,
         snr     :: float() | undefined}).

%% What we know about a node on the mesh.
-record(mesh_node,
        {key            :: {meshtastic | meshcore, binary()},
         net            :: meshtastic | meshcore,
         id             :: binary(),
         long_name      :: binary() | undefined,
         short_name     :: binary() | undefined,
         battery        :: integer() | undefined,   % percent
         voltage        :: float() | undefined,
         lat            :: float() | undefined,
         lon            :: float() | undefined,
         last_heard     :: integer() | undefined,   % unix seconds
         heard_by = []  :: [atom()],
         packets = 0    :: non_neg_integer()}).

%% A bridge (gateway) that can send on the mesh.
-record(gateway,
        {name      :: atom(),
         net       :: meshtastic | meshcore,
         module    :: module(),          % implements send_text/3
         pid       :: pid(),
         connected :: boolean()}).
