#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

while read -r host role instance rdma_ip http_ip; do
    printf '=== 停止 %s ===\n' "$host"
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$host" \
        "docker exec $CONTAINER bash -lc \"pkill -TERM -f '[s]glang' || true\""
done < <(node_rows)
