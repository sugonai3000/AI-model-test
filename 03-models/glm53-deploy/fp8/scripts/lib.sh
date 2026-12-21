#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=${ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}
CONFIG=${CONFIG:-$ROOT/cluster.env}

[[ -r "$CONFIG" ]] || {
    printf '缺少配置: %s\n' "$CONFIG" >&2
    printf '先执行: cp %s/assets/cluster.env.example %s/cluster.env\n' "$ROOT" "$ROOT" >&2
    exit 2
}

# shellcheck disable=SC1090
source "$CONFIG"

NODES_FILE=${NODES_FILE:-$ROOT/nodes.tsv}
PR_OVERLAY=${PR_OVERLAY:-$ROOT/assets/overrides/grammar_manager.py}
P_SCRIPT=${P_SCRIPT:-$ROOT/assets/runtime/p.sh}
D_SCRIPT=${D_SCRIPT:-$ROOT/assets/runtime/d.sh}
DEEPEP_CFG=${DEEPEP_CFG:-$ROOT/assets/runtime/deepep_cfg40.json}
TOPO_CONFIG=${TOPO_CONFIG:-$ROOT/assets/runtime/topo.config}
PR_TARGET=/usr/local/lib/python3.10/dist-packages/sglang/srt/constrained/grammar_manager.py
PR_SHA=fd3efad0302008aeb1fb55444ec1ad9a4301eab3df4d26294fb573fd1c1997ba

[[ -r "$NODES_FILE" ]] || {
    printf '缺少节点文件: %s\n' "$NODES_FILE" >&2
    exit 2
}

node_rows() {
    awk 'NF && $1 !~ /^#/ && $1 != "host" {print $0}' "$NODES_FILE"
}

first_row() {
    node_rows | awk -v role="$1" -v inst="$2" '$2==role && $3==inst {print; exit}'
}

group_rows() {
    node_rows | awk -v role="$1" -v inst="$2" '$2==role && $3==inst {print}'
}

control_row() {
    first_row D 1
}

validate_config() {
    local required=(IMAGE CONTAINER MODEL_PATH SERVED_MODEL_NAME)
    local name
    for name in "${required[@]}"; do
        [[ -n "${!name:-}" ]] || {
            printf '配置缺少 %s: %s\n' "$name" "$CONFIG" >&2
            exit 2
        }
    done
    [[ -r "$PR_OVERLAY" ]] || {
        printf '缺少 PR #71 文件: %s\n' "$PR_OVERLAY" >&2
        exit 2
    }
    local hash
    hash=$(sha256sum "$PR_OVERLAY" | awk '{print $1}')
    [[ "$hash" == "$PR_SHA" ]] || {
        printf 'PR #71 哈希不一致: %s\n' "$hash" >&2
        exit 2
    }
}
