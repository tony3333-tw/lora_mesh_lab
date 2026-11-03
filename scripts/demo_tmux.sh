#!/usr/bin/env bash
# Open the whole lora_mesh demo in tmux (Linux / macOS / WSL2).
#
#   window "demo":   Terminal 1 (rebar3 shell, top)
#                    Terminal 4 (mosquitto_sub) | Terminal 2 (bot) | Terminal 3 (client)
#   window "web":    Terminal 5 (dashboard, http://localhost:8080/)
#   window "broker": Mosquitto, only if it isn't already running
#
# Switch windows: Ctrl-b n / Ctrl-b p.   Move between panes: Ctrl-b arrow.
# Stop everything: tmux kill-session -t lora_mesh

set -e
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
S=lora_mesh

need() {
    command -v "$1" >/dev/null 2>&1 || { echo "missing: $1  ($2)"; exit 1; }
}
need tmux "sudo apt install tmux"
need rebar3 "https://rebar3.org/docs/getting-started/"
need mosquitto_sub "sudo apt install mosquitto mosquitto-clients"
need python3 "sudo apt install python3"
python3 -c "import paho.mqtt" 2>/dev/null \
    || { echo "missing: paho-mqtt  (pip install -r python/requirements.txt)"; exit 1; }

broker_up() {
    (exec 3<>/dev/tcp/127.0.0.1/1883) 2>/dev/null
}

# compile once, so the two Erlang shells don't both compile at the same time
rebar3 compile

tmux kill-session -t "$S" 2>/dev/null || true

if broker_up; then
    tmux new-session -d -s "$S" -n demo -x 220 -y 55
else
    echo "Mosquitto not running: starting it in tmux window 'broker'"
    tmux new-session -d -s "$S" -n broker -x 220 -y 55 \
         "mosquitto -c '$ROOT/scripts/mosquitto.conf' -v"
    for _ in 1 2 3 4 5 6 7 8 9 10; do broker_up && break; sleep 0.5; done
    tmux new-window -t "$S" -n demo
fi

# --- window "demo" ------------------------------------------------------
# Terminal 1: the mesh side
tmux send-keys -t "$S:demo" "rebar3 shell --sname lora_mesh" C-m
# bottom row
tmux split-window -v -t "$S:demo" -l 40%
tmux send-keys -t "$S:demo.1" "mosquitto_sub -h 127.0.0.1 -t 'mesh/#' -v" C-m
tmux split-window -h -t "$S:demo.1" -l 66%
tmux send-keys -t "$S:demo.2" "cd python && python3 demo_bot.py" C-m
tmux split-window -h -t "$S:demo.2" -l 50%
# Terminal 3: typed, not run -- press Enter to send
# (short wait so the shell prompt is drawn first)
sleep 1
tmux send-keys -t "$S:demo.3" "cd python && clear" C-m
tmux send-keys -t "$S:demo.3" "python3 lora_mesh_client.py send ping"

# --- window "web" -------------------------------------------------------
tmux new-window -t "$S" -n web
tmux send-keys -t "$S:web" \
     "rebar3 shell --sname lora_mesh_web --config config/web.config --apps lora_mesh_web" C-m

tmux select-window -t "$S:demo"
tmux select-pane -t "$S:demo.3"
echo "Dashboard: http://localhost:8080/"
exec tmux attach -t "$S"
