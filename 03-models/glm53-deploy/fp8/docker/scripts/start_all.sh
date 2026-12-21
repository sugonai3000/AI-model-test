#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
validate_config

RUN_TAG=$(date +%Y%m%d-%H%M%S)
LOG_DIR="$ROOT/logs/run-$RUN_TAG"
mkdir -p "$LOG_DIR"

mapfile -t D_ROWS < <(node_rows | awk '$2=="D"')
[[ ${#D_ROWS[@]} -gt 0 ]] || { echo 'nodes.tsv 中没有 D 节点' >&2; exit 2; }

mapfile -t P_IDS < <(node_rows | awk '$2=="P"{print $3}' | sort -n -u)
[[ ${#P_IDS[@]} -gt 0 ]] || { echo 'nodes.tsv 中没有 P 节点' >&2; exit 2; }

launch() {
    local host=$1 script=$2 log_name=$3 rank=$4 nnodes=$5 master_ip=$6
    local log="$LOG_DIR/$log_name"
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$host" \
        "docker exec -d $CONTAINER bash -lc 'cd $ROOT && exec env MODEL_PATH=$MODEL_PATH SERVED_MODEL_NAME=$SERVED_MODEL_NAME DIST_INIT_IP=$master_ip DIST_PORT=$DIST_PORT HTTP_PORT=$HTTP_PORT BOOTSTRAP_PORT=$BOOTSTRAP_PORT NODE_RANK=$rank NNODES=$nnodes NCCL_SOCKET_IFNAME=$NCCL_SOCKET_IFNAME NCCL_IB_DEVICES=$NCCL_IB_DEVICES NCCL_IB_HCA=$NCCL_IB_HCA MPI_LIB_DIR=$MPI_LIB_DIR DEEPEP_CFG=$DEEPEP_CFG TOPO_CONFIG=$TOPO_CONFIG RADIX_ARGS=\"$RADIX_ARGS\" NUMA_ARGS_P=\"$NUMA_ARGS_P\" NUMA_ARGS_D=\"$NUMA_ARGS_D\" P_TP_SIZE=$P_TP_SIZE P_EP_SIZE=$P_EP_SIZE P_CP_SIZE=$P_CP_SIZE D_TP_SIZE=$D_TP_SIZE D_DP_SIZE=$D_DP_SIZE D_EP_SIZE=$D_EP_SIZE P_MEM_FRACTION=$P_MEM_FRACTION D_MEM_FRACTION=$D_MEM_FRACTION P_MAX_RUNNING=$P_MAX_RUNNING D_MAX_RUNNING=$D_MAX_RUNNING D_CUDA_GRAPH_MAX_BS=$D_CUDA_GRAPH_MAX_BS TOKENIZER_WORKERS=$TOKENIZER_WORKERS D_TOKENIZER_WORKERS=$TOKENIZER_WORKERS P_CHUNKED_PREFILL=$P_CHUNKED_PREFILL P_MAX_PREFILL_TOKENS=$P_MAX_PREFILL_TOKENS bash $script > $log 2>&1'"
}

wait_backend() {
    local host=$1 ip=$2
    for _ in $(seq 1 240); do
        if ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=yes "$host" \
            "curl --noproxy '*' -fsS --max-time 3 http://$ip:$HTTP_PORT/get_server_info >/dev/null 2>&1"; then
            printf 'READY %s %s:%s\n' "$host" "$ip" "$HTTP_PORT"
            return 0
        fi
        sleep 5
    done
    return 1
}

D_MASTER_IP=$(awk '{print $4}' <<<"${D_ROWS[0]}")
D_NODES=${#D_ROWS[@]}
for i in "${!D_ROWS[@]}"; do
    read -r host _ _ _ _ <<<"${D_ROWS[$i]}"
    launch "$host" "$D_SCRIPT" "D-rank$i-$host.log" "$i" "$D_NODES" "$D_MASTER_IP"
    sleep 2
done

for id in "${P_IDS[@]}"; do
    mapfile -t rows < <(group_rows P "$id")
    master_ip=$(awk '{print $4}' <<<"${rows[0]}")
    nnodes=${#rows[@]}
    for i in "${!rows[@]}"; do
        read -r host _ _ _ _ <<<"${rows[$i]}"
        launch "$host" "$P_SCRIPT" "P${id}-rank$i-$host.log" "$i" "$nnodes" "$master_ip"
        sleep 1
    done
done

D_FIRST_HOST=$(awk '{print $1}' <<<"${D_ROWS[0]}")
D_HTTP_IP=$(awk '{print $5}' <<<"${D_ROWS[0]}")
wait_backend "$D_FIRST_HOST" "$D_HTTP_IP"
for id in "${P_IDS[@]}"; do
    row=$(first_row P "$id")
    host=$(awk '{print $1}' <<<"$row")
    ip=$(awk '{print $5}' <<<"$row")
    wait_backend "$host" "$ip"
done

control_host=$(awk '{print $1}' <<<"${D_ROWS[0]}")
control_ip=$(awk '{print $5}' <<<"${D_ROWS[0]}")
router_args=(--pd-disaggregation)
for id in "${P_IDS[@]}"; do
    row=$(first_row P "$id")
    ip=$(awk '{print $5}' <<<"$row")
    router_args+=(--prefill "http://$ip:$HTTP_PORT" "$BOOTSTRAP_PORT")
done
router_args+=(--decode "http://$D_HTTP_IP:$HTTP_PORT")
router_args+=(--prefill-policy round_robin --decode-policy round_robin)
router_args+=(--tokenizer-path "$MODEL_PATH" --host 0.0.0.0 --port "$ROUTER_PORT")
router_args+=(--prometheus-port "$ROUTER_PROMETHEUS_PORT")
router_args+=(--request-timeout-secs 72000 --queue-timeout-secs 1800)
router_args+=(--health-check-timeout-secs 120 --health-check-interval-secs 30)
router_args+=(--health-check-endpoint /health)

router_cmd="python3 -m sglang_router.launch_router"
for arg in "${router_args[@]}"; do
    printf -v quoted '%q' "$arg"
    router_cmd+=" $quoted"
done

ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$control_host" \
    "docker exec -d $CONTAINER bash -lc 'cd $ROOT && exec env HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 $router_cmd > $LOG_DIR/router.out 2>&1'"

for _ in $(seq 1 120); do
    if ssh -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=yes "$control_host" \
        "curl --noproxy '*' -fsS --max-time 3 http://127.0.0.1:$ROUTER_PORT/health >/dev/null 2>&1"; then
        break
    fi
    sleep 2
done

printf '服务入口: http://%s:%s\n日志: %s\n' "$control_ip" "$ROUTER_PORT" "$LOG_DIR"
