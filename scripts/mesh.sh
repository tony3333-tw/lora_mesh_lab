#!/usr/bin/env bash
# Terminal 1: fake boards + bridges + router + handler + registry + MQTT
cd "$(dirname "$0")/.."
exec rebar3 shell --sname lora_mesh
