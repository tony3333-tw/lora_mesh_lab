# lora_mesh_lab

Meshtastic **and** MeshCore radios → **MQTT**, in Erlang, with a simulator
so you can run the whole system on one laptop with **no radios**.
A web dashboard (Yaws + htmx) and a Python client show how other people
build on top of it.

```
+--------------------------------------------------------------+
| Terminal 1: rebar3 shell  (one Erlang VM)                    |
|                                                              |
|   lora_mesh_demo_meshtastic      lora_mesh_demo_meshcore     |
|   ("events on air")              ("events on air")           |
|        |                               |                     |
|        v                               v                     |
|   fake boards:  home   hill       fake radio:  roof          |
|   (Heltec V4 + Wi-Fi,             (MeshCore companion,       |
|    Meshtastic TCP API)             TCP)                      |
|        |  (TCP)                        |  (TCP)              |
|        v                               v                     |
|   bridges: lora_mesh_node         lora_mesh_meshcore_node    |
|            home / hill            roof                       |
|        |                               |                     |
|        +---------------+---------------+                     |
|                        v                                     |
|   lora_mesh_router    (merge: same net + sender + id)        |
|        |                                                     |
|        v                                                     |
|   lora_mesh_handler   (text / battery / position / name)     |
|        |                                                     |
|        v                                                     |
|   lora_mesh_registry  (node list, gateway list)              |
|        |                                                     |
|        v                                                     |
|   lora_mesh_connector_mqtt                                   |
+--------------------------------------------------------------+
         |                     ^
  mesh/rx, mesh/node/#,        |  mesh/tx
  mesh/gateway/#, tx/result    |
         v                     |
+--------------------------------------------------------------+
|   Mosquitto broker  (port 1883)                              |
+--------------------------------------------------------------+
     |              |                 ^                |    ^
     v              v                 |                v    |
+------------+ +--------------+ +---------------+ +--------------+
| Terminal 4 | | Terminal 2   | | Terminal 3    | | Terminal 5   |
| mosquitto_ | | demo_bot.py  | | lora_mesh_    | | web dashboard|
| sub        | | reads, and   | | client send   | | (Yaws+htmx)  |
| (reads all)| | sends pong   | | (sends only)  | | reads + sends|
+------------+ +--------------+ +---------------+ +--------------+
```

Everything below the broker talks **only MQTT** — it never touches
Erlang internals or radios. That is the point: hobby groups can build on
the Python API without learning Erlang.

---

## 1. Install (once)

You need **Linux, macOS or WSL2** (on Windows, use WSL2 — Ubuntu works
well; the Yaws build runs a shell script).

| What | Ubuntu / Debian / WSL2 / Raspberry Pi OS | macOS |
|---|---|---|
| Erlang/OTP **27 or newer** | see note below | `brew install erlang` |
| rebar3 | see note below | `brew install rebar3` |
| Mosquitto + clients | `sudo apt install mosquitto mosquitto-clients` | `brew install mosquitto` |
| tmux (optional) | `sudo apt install tmux` | `brew install tmux` |
| Python 3 + paho-mqtt | `pip install -r python/requirements.txt` | same |

> **Erlang 27+ on Ubuntu:** the distro package is often older. Use
> [asdf](https://asdf-vm.com) / [kerl](https://github.com/kerl/kerl), or the
> Erlang Solutions packages. Check with
> `erl -noshell -eval 'io:format("~s~n",[erlang:system_info(otp_release)]), halt().'`
> rebar3: download the `rebar3` file from https://rebar3.org, `chmod +x`,
> put it on your PATH.

Then:

```sh
git clone <this repo> lora_mesh_lab
cd lora_mesh_lab
rebar3 compile
```

## 2. Run the demo

### Fast way: everything in tmux

```sh
./scripts/demo_tmux.sh
```

It starts Mosquitto if needed, opens Terminals 1–4 in one window and the
dashboard in a second window (`Ctrl-b n` to switch). Then open
**http://localhost:8080/**.

### By hand: five terminals

Start Mosquitto first (`sudo systemctl start mosquitto`, or
`mosquitto -c scripts/mosquitto.conf -v`). Then:

| Terminal | Command | What you see |
|---|---|---|
| 1 | `rebar3 shell --sname lora_mesh` | bridges connecting, every message, `TX on air` |
| 2 | `cd python && python3 demo_bot.py` | text messages; answers `ping` with `pong` |
| 3 | `cd python && python3 lora_mesh_client.py send "hello mesh"` | `ok: gateway home put it on air` |
| 4 | `mosquitto_sub -h 127.0.0.1 -t 'mesh/#' -v` | every MQTT message, raw JSON |
| 5 | `rebar3 shell --sname lora_mesh_web --config config/web.config --apps lora_mesh_web` | dashboard on http://localhost:8080/ |

Start order does not matter: every client retries until the broker and
the boards are there.

## 3. Things to try

In **Terminal 1** (the Erlang shell):

```erlang
%% make an imaginary node say something; demo_bot answers "pong"
lora_mesh_demo_meshtastic:say("Alice", "ping").
lora_mesh_demo_meshcore:say("Carol", "ping").

%% heard by only one gateway (no merge)
lora_mesh_demo_meshtastic:say("Bob", "only the hill hears this", [hill]).

%% unplug a board: the dashboard shows the gateway offline,
%% mesh/tx falls back to the other gateway
lora_mesh_fake_board:power(hill, off).
lora_mesh_fake_board:power(hill, on).

%% quiet please (stop the random traffic) / go on
lora_mesh_demo_meshtastic:pause().
lora_mesh_demo_meshtastic:resume().

%% look inside
lora_mesh_registry:list().          % nodes, as records
lora_mesh_router:stats().           % #{unique, merged, late}

%% send from Erlang (same path as mesh/tx)
lora_mesh_connector_mqtt:send(meshtastic, <<"^all">>, "hello from Erlang").
```

In **Terminal 3** (Python):

```sh
python3 lora_mesh_client.py send "hi" --via hill
python3 lora_mesh_client.py send "hi carol" --net meshcore --to c4a01e0000aa
python3 lora_mesh_client.py listen --all
python3 lora_mesh_client.py nodes
```

From **any** MQTT tool:

```sh
mosquitto_pub -t mesh/tx -m '{"net":"meshtastic","to":"^all","text":"hello"}'
```

### What "merge" means

`home` and `hill` are two boards at different places. When a node
transmits, often **both** hear it. Without the router, every message would
appear twice. The router waits `merge_ms` (300 ms) after the first copy;
copies with the same **net + sender + packet id** are folded into one
message whose `via` lists every gateway, best signal first:

```json
{"net":"meshtastic","from":"!b0b0ca12","from_name":"Bob Car","type":"text",
 "text":"hello","via":[{"gateway":"hill","rssi":-88,"snr":8.0},
                       {"gateway":"home","rssi":-96,"snr":6.0}], ...}
```

`Weather Hill` is only in range of `hill`; `Alice` is mostly heard by `home`.
Watch the **Heard by** column in the dashboard.

## 4. MQTT topics

Prefix `mesh` (set `topic_prefix` in `config/*.config`).

| Topic | Dir | Retained | Payload |
|---|---|---|---|
| `mesh/rx` | out | no | one merged packet: `net, from, from_name, to, id, type, time, via[]` + type fields |
| `mesh/node/<net>/<id>` | out | **yes** | `net, id, long_name, short_name, battery, voltage, lat, lon, last_heard, heard_by[], packets` |
| `mesh/gateway/<name>` | out | **yes** | `name, net, connected` |
| `mesh/tx` | **in** | no | `{"net":"meshtastic"\|"meshcore", "to":"^all"\|<id>, "text":"...", "via":<gateway>?}` |
| `mesh/tx/result` | out | no | `{"ok":true,"gateway":"home"}` or `{"ok":false,"error":"..."}` |

`type` fields: `text` → `text`; `battery` → `battery` (%), `voltage`;
`position` → `lat`, `lon`; `name` → `long_name`, `short_name`.

Node ids: Meshtastic `!a1c3e001`; MeshCore the first 6 bytes of the
public key in hex (`c4a01e0000aa`). `^all` = everyone (MeshCore: channel 0).

Because node and gateway topics are **retained**, a client that connects
late (the dashboard, `lora_mesh_client.py nodes`) gets the full list at once.

## 5. What is real and what is simulated

| Part | Status |
|---|---|
| Router, handler, registry, MQTT connector | real — same code for real radios |
| MQTT client (`lora_mesh_mqtt`) | real MQTT 3.1.1, QoS 0, no dependencies |
| Meshtastic **framing** (`0x94 0xC3` + length) | real |
| Meshtastic **payload** | **JSON stand-in for protobuf**, same field names (`my_info.my_node_num`, `packet.decoded.portnum`, `rx_rssi` …) |
| MeshCore **framing** (`>` / `<` + LE length) | real |
| MeshCore **payload** | **JSON stand-in for the binary codes**, same names (`CONTACT_MSG_RECV`, `ADVERT`, `SELF_INFO` …) |
| Boards and radio traffic | simulated (`lora_mesh_demo`) |

### Moving to real Heltec V4 boards

1. Replace `decode_payload/1` / `encode_payload/1` in
   `lora_mesh_meshtastic_codec.erl` with protobuf (e.g. `gpb` +
   [meshtastic/protobufs](https://github.com/meshtastic/protobufs)), keeping
   the same map shape. Same idea for `lora_mesh_meshcore_codec.erl` and the
   MeshCore companion protocol.
2. In `config/mesh.config`, set the board's Wi-Fi IP:
   `{home, "192.168.1.50", 4403}`.
3. Remove `lora_mesh_demo` from the `shell` apps in `rebar.config`
   (and from the `lora_mesh` release).

Nothing after the bridges changes, and neither do the Python tools or
the dashboard.

## 6. Project layout

```
apps/
  lora_mesh_mqtt/        minimal MQTT client (library, no processes)
  lora_mesh_core/        router, handler, registry, connector_mqtt
    include/lora_mesh.hrl   #packet{}, #via{}, #mesh_node{}, #gateway{}
  lora_mesh_meshtastic/  lora_mesh_node (bridge) + codec
  lora_mesh_meshcore/    lora_mesh_meshcore_node (bridge) + codec
  lora_mesh_demo/        fake boards + "events on air"
  lora_mesh_web/         Yaws + htmx dashboard (MQTT client only)
    priv/www/            index.html, css, htmx (vendored, works offline)
config/
  mesh.config            Terminal 1: broker, gateways, merge window
  web.config             Terminal 5: web port, broker
python/
  lora_mesh_client.py    Python API + command line
  demo_bot.py            ping -> pong bot (about 12 lines of logic)
scripts/
  demo_tmux.sh           everything in tmux
  mesh.sh, web.sh        Terminal 1 / Terminal 5
  mosquitto.conf         local demo broker
```

The dashboard page is plain HTML: redesign it in Pinegrow or any editor.
Keep the elements that have an `id` and `hx-*` attributes — those are
the slots Erlang fills (`lora_mesh_web_frag.erl` lists them).

## 7. Self-contained releases

For the Raspberry Pi (or any machine without Erlang installed):

```sh
rebar3 as mesh release -n lora_mesh
rebar3 as web  release -n lora_mesh_web
_build/mesh/rel/lora_mesh/bin/lora_mesh foreground
_build/web/rel/lora_mesh_web/bin/lora_mesh_web foreground
```

Releases include the Erlang runtime (`include_erts`), so build them on
the same OS/CPU you run them on (build on the Pi for the Pi).
`bin/lora_mesh remote_console` opens a shell on the running node.

## Troubleshooting

| Symptom | Fix |
|---|---|
| dashboard says **broker DOWN** | start Mosquitto; everything reconnects by itself |
| `eaddrinuse` on 4403/4404/5000/8080 | something else uses the port: change it in `config/*.config` / app env |
| `rebar3 shell` says *node name in use* | another Terminal 1 is still running; quit it with `q().` |
| `paho-mqtt is missing` | `pip install -r python/requirements.txt` |
| `mesh/tx/result` says *no connected gateway* | that net's board is off (`power(..., on)`) or `via` names a gateway of the other net |

License: GPL-3.0-or-later.
