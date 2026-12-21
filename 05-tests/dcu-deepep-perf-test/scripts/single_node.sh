#!/usr/bin/env bash
# 阶段一：单节点自检（4 卡，约 2 分钟；对应报告 v1.0 §3.3）
# 用法（在节点 0 上执行一次）: WORK_DIR=... IFACE=eno2 NPROC=4 bash single_node.sh
# 产出: $WORK_DIR/logs/single_intranode_<host>.log / single_ll_<host>.log，并自动汇总
set -uo pipefail

CONTAINER="${CONTAINER:-deepep_$(hostname)}"
WORK_DIR="${WORK_DIR:-}"
IFACE="${IFACE:-eno2}"
NPROC="${NPROC:-4}"
TIMEOUT="${TIMEOUT:-900}"
HOST="$(hostname)"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -n "$WORK_DIR" ] || { echo "ERROR: 必须指定 WORK_DIR" >&2; exit 2; }
LOG_DIR="$WORK_DIR/logs"
mkdir -p "$LOG_DIR"

COMMON=(-e NCCL_IB_DISABLE=1 -e NCCL_SOCKET_IFNAME="$IFACE" -e GLOO_SOCKET_IFNAME="$IFACE" \
        -e HIP_BUFFER_EXTRA_SIZE=0 -e ROCSHMEM_GDR_DISABLE_XDP=1)

echo "[1/2] 单节点 Normal 高吞吐自检（$NPROC 卡）..."
docker exec "${COMMON[@]}" -e DEEP_EP_NORMAL_MNVL=1 -e ROCSHMEM_HEAP_SIZE=3737418240 \
  "$CONTAINER" bash -lc "cd '$WORK_DIR/tests' && timeout $TIMEOUT python3 test_intranode.py --num-processes $NPROC" \
  > "$LOG_DIR/single_intranode_${HOST}.log" 2>&1
RC1=$?
echo "  exit=$RC1  log=$LOG_DIR/single_intranode_${HOST}.log"

echo "[2/2] 单节点 Low-Latency 自检（$NPROC 卡）..."
docker exec "${COMMON[@]}" -e ROCSHMEM_HEAP_SIZE=4737418240 -e ROCSHMEM_IPC_MNVL=1 \
  "$CONTAINER" bash -lc "unset DEEP_EP_NORMAL_MNVL; cd '$WORK_DIR/tests' && timeout $TIMEOUT python3 test_low_latency.py --num-processes $NPROC" \
  > "$LOG_DIR/single_ll_${HOST}.log" 2>&1
RC2=$?
echo "  exit=$RC2  log=$LOG_DIR/single_ll_${HOST}.log"

if [ -f "$SELF_DIR/parse_bench.py" ]; then
  python3 "$SELF_DIR/parse_bench.py" "$LOG_DIR/single_intranode_${HOST}.log" "$LOG_DIR/single_ll_${HOST}.log" || true
fi

[ "$RC1" -eq 0 ] && [ "$RC2" -eq 0 ]
