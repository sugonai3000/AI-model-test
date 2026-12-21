#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

control=$(control_row)
host=$(awk '{print $1}' <<<"$control")
ip=$(awk '{print $5}' <<<"$control")

ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$host" \
    "curl --noproxy '*' -fsS http://127.0.0.1:$ROUTER_PORT/health && echo && curl --noproxy '*' -fsS http://127.0.0.1:$ROUTER_PORT/workers"

printf '\nRouter: http://%s:%s\n' "$ip" "$ROUTER_PORT"
