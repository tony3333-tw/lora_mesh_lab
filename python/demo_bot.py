#!/usr/bin/env python3
"""
demo_bot.py -- Terminal 2 in the demo.

Reads every text message from the mesh (mesh/rx) and answers "ping"
with "pong" -- back to the sender, on the same network
(Meshtastic or MeshCore).  Twelve lines of logic on top of
lora_mesh_client, to show how little a hobby group needs to write.

    python demo_bot.py
    python demo_bot.py --host 192.168.1.20
"""

import argparse

from lora_mesh_client import LoraMesh, describe


def main():
    ap = argparse.ArgumentParser(description="ping -> pong bot")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=1883)
    args = ap.parse_args()

    mesh = LoraMesh(args.host, args.port, client_id="demo_bot")

    def on_text(msg):
        print(describe(msg), flush=True)
        if msg.get("text", "").strip().lower() == "ping":
            mesh.reply(msg, "pong")
            print(f"   -> pong to {msg['from_name']} ({msg['net']})",
                  flush=True)

    mesh.on_text = on_text
    print(f"demo_bot: listening on {args.host}:{args.port}, "
          "answering ping with pong (Ctrl-C to stop)")
    try:
        mesh.loop_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
