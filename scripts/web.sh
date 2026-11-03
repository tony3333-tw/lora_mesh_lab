#!/usr/bin/env bash
# Terminal 5: the dashboard on http://localhost:8080/ (an MQTT client)
cd "$(dirname "$0")/.."
exec rebar3 shell --sname lora_mesh_web --config config/web.config --apps lora_mesh_web
