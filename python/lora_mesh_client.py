#!/usr/bin/env python3
"""
lora_mesh_client -- the open Python API for lora_mesh.

lora_mesh (Erlang) bridges Meshtastic / MeshCore radios to MQTT.
This module talks to that MQTT side, so Python users never need to
touch Erlang or the radios:

    from lora_mesh_client import LoraMesh

    mesh = LoraMesh("127.0.0.1")
    mesh.on_text = lambda msg: print(msg["from_name"], msg["text"])
    mesh.send("hello mesh")                       # Meshtastic, everyone
    mesh.send("hi", to="c4a01e0000aa", net="meshcore")
    mesh.loop_forever()

Command line (Terminal 3 in the demo):

    python lora_mesh_client.py send "hello mesh"
    python lora_mesh_client.py send "hi carol" --net meshcore --to c4a01e0000aa
    python lora_mesh_client.py listen            # print text messages
    python lora_mesh_client.py nodes             # list known nodes

Topics (prefix "mesh"):
    mesh/rx                  every received packet (JSON)
    mesh/node/<net>/<id>     node info (retained)
    mesh/gateway/<name>      gateway status (retained)
    mesh/tx                  publish here to send
    mesh/tx/result           did a gateway take it?

Needs: pip install paho-mqtt   (version 2.x)
"""

import argparse
import json
import sys
import time

try:
    import paho.mqtt.client as mqtt
except ImportError:
    sys.exit("paho-mqtt is missing:  pip install paho-mqtt")


class LoraMesh:
    """A small, callback-based client for the lora_mesh MQTT topics."""

    def __init__(self, host="127.0.0.1", port=1883, prefix="mesh",
                 client_id=None):
        self.prefix = prefix
        self.nodes = {}          # (net, id) -> node dict
        self.gateways = {}       # name -> gateway dict

        # Callbacks: set any of these to a function taking one dict.
        self.on_text = None      # text messages only
        self.on_rx = None        # every packet (text, battery, ...)
        self.on_node = None      # node info changed
        self.on_result = None    # result of a send

        self._client = mqtt.Client(
            mqtt.CallbackAPIVersion.VERSION2,
            client_id=client_id or "")
        self._client.on_connect = self._on_connect
        self._client.on_message = self._on_message
        self._client.connect(host, port, keepalive=30)

    # -- sending ------------------------------------------------------

    def send(self, text, to="^all", net="meshtastic", via=None):
        """Ask lora_mesh to transmit `text`.

        to:  "^all" (everyone / MeshCore channel 0) or a node id
             ("!a1c3e001" for Meshtastic, a 12-hex-char key prefix
             for MeshCore)
        via: a gateway name ("home", "hill", "roof"), or None for any
        """
        req = {"net": net, "to": to, "text": text}
        if via:
            req["via"] = via
        info = self._client.publish(f"{self.prefix}/tx", json.dumps(req))
        return info

    def reply(self, msg, text):
        """Answer a received text message: back to its sender, on the
        same net, through the gateway that heard it best."""
        vias = msg.get("via") or []
        via = vias[0]["gateway"] if vias else None
        return self.send(text, to=msg["from"], net=msg["net"], via=via)

    def find_node(self, name, net=None):
        """First node whose long name starts with `name` (case-insensitive)."""
        name = name.lower()
        for (n_net, _id), node in sorted(self.nodes.items()):
            long_name = (node.get("long_name") or "").lower()
            if long_name.startswith(name) and (net is None or net == n_net):
                return node
        return None

    # -- running ------------------------------------------------------

    def loop_forever(self):
        self._client.loop_forever()

    def loop_start(self):
        self._client.loop_start()

    def loop_stop(self):
        self._client.loop_stop()

    def disconnect(self):
        self._client.disconnect()

    # -- internals ----------------------------------------------------

    def _on_connect(self, client, userdata, flags, reason_code, properties):
        p = self.prefix
        client.subscribe([(f"{p}/rx", 0),
                          (f"{p}/node/#", 0),
                          (f"{p}/gateway/#", 0),
                          (f"{p}/tx/result", 0)])

    def _on_message(self, client, userdata, message):
        try:
            data = json.loads(message.payload)
        except ValueError:
            return
        parts = message.topic[len(self.prefix) + 1:].split("/")
        if parts == ["rx"]:
            _call(self.on_rx, data)
            if data.get("type") == "text":
                _call(self.on_text, data)
        elif parts[0] == "node" and len(parts) == 3:
            self.nodes[(parts[1], parts[2])] = data
            _call(self.on_node, data)
        elif parts[0] == "gateway" and len(parts) == 2:
            self.gateways[parts[1]] = data
        elif parts == ["tx", "result"]:
            _call(self.on_result, data)


def _call(fn, arg):
    if fn is not None:
        fn(arg)


def describe(msg):
    """One line for a received packet."""
    vias = ", ".join(
        v["gateway"] + (f" {v['rssi']}dBm" if v.get("rssi") is not None else "")
        for v in msg.get("via", []))
    t = msg.get("type")
    if t == "text":
        what = f'"{msg.get("text")}"'
    elif t == "battery":
        what = f"battery {msg.get('battery')}%"
    elif t == "position":
        what = f"position {msg.get('lat'):.4f}, {msg.get('lon'):.4f}"
    elif t == "name":
        what = f"is {msg.get('long_name')}"
    else:
        what = t
    return f"[{msg.get('net')}] {msg.get('from_name')}: {what}   (via {vias})"


# ---------------------------------------------------------------------
# command line
# ---------------------------------------------------------------------

def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Talk to lora_mesh over MQTT.")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=1883)
    ap.add_argument("--prefix", default="mesh")
    sub = ap.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("send", help="send a text message")
    s.add_argument("text")
    s.add_argument("--to", default="^all",
                   help='node id or "^all" (default)')
    s.add_argument("--net", default="meshtastic",
                   choices=["meshtastic", "meshcore"])
    s.add_argument("--via", default=None,
                   help="gateway to use (home, hill, roof)")

    li = sub.add_parser("listen", help="print received packets")
    li.add_argument("--all", action="store_true",
                    help="also battery / position / name packets")

    sub.add_parser("nodes", help="list known nodes and exit")

    args = ap.parse_args(argv)
    mesh = LoraMesh(args.host, args.port, args.prefix)

    if args.cmd == "send":
        done = {}
        mesh.on_result = lambda r: done.setdefault("r", r)
        mesh.loop_start()
        time.sleep(0.3)                      # let the subscription settle
        mesh.send(args.text, to=args.to, net=args.net, via=args.via)
        for _ in range(30):                  # wait up to 3 s for a result
            if "r" in done:
                break
            time.sleep(0.1)
        mesh.loop_stop()
        r = done.get("r")
        if r is None:
            print("sent to mesh/tx (no result: is lora_mesh running?)")
            return 1
        if r.get("ok"):
            print(f"ok: gateway {r.get('gateway')} put it on air")
            return 0
        print(f"rejected: {r.get('error')}")
        return 1

    if args.cmd == "listen":
        handler = (lambda m: print(describe(m), flush=True))
        if args.all:
            mesh.on_rx = handler
        else:
            mesh.on_text = handler
        print("listening on", f"{args.prefix}/rx", "(Ctrl-C to stop)")
        try:
            mesh.loop_forever()
        except KeyboardInterrupt:
            pass
        return 0

    if args.cmd == "nodes":
        mesh.loop_start()
        time.sleep(1.0)                      # retained messages arrive now
        mesh.loop_stop()
        for (net, nid), n in sorted(mesh.nodes.items()):
            batt = n.get("battery")
            batt = f"{batt}%" if batt is not None else "-"
            print(f"{net:<11} {nid:<14} {n.get('long_name') or '?':<20} "
                  f"batt {batt:<5} heard by {','.join(n.get('heard_by', []))}")
        return 0


if __name__ == "__main__":
    sys.exit(main())
