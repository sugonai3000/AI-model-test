#!/usr/bin/env bash
# 两节点测试的单节点执行器（每节点各执行一次；由 launch_2node.sh 远程调用，也可手工分节点执行）
# 用法: node_run.sh <normal|ll|press> <node-rank: 0|1> [seeds]
# 环境变量:
#   WORK_DIR     (必填) 共享工作目录
#   MASTER_ADDR  (必填) 节点 0 通信网卡 IP
#   MASTER_PORT=4456 NNODES=2 NPROC=4 IFACE=eno2 TIMEOUT=21600
#   CONTAINER    (可选) 默认 deepep_<hostname>
set -u

MODE=${1:?mode: normal|ll|press}
RANK=${2:?node-rank: 0 或 1}
SEEDS=${3:-20}

CONTAINER="${CONTAINER:-deepep_$(hostname)}"
WORK_DIR="${WORK_DIR:?必须指定 WORK_DIR}"
MASTER_ADDR="${MASTER_ADDR:?必须指定 MASTER_ADDR（节点0 通信网卡 IP）}"
MASTER_PORT="${MASTER_PORT:-4456}"
NNODES="${NNODES:-2}"
NPROC="${NPROC:-4}"
IFACE="${IFACE:-eno2}"
TIMEOUT="${TIMEOUT:-21600}"
LOG_DIR="$WORK_DIR/logs"
mkdir -p "$LOG_DIR"

COMMON="-e NCCL_IB_DISABLE=1 -e NCCL_SOCKET_IFNAME=$IFACE -e GLOO_SOCKET_IFNAME=$IFACE -e HIP_BUFFER_EXTRA_SIZE=0 -e ROCSHMEM_GDR_DISABLE_XDP=1 -e ROCSHMEM_MAX_NUM_CONTEXTS=48 -e ROCSHMEM_IPC_MNVL=1"
PRE=""
case "$MODE" in
  normal)
    DIR=tests; EXTRA="-e DEEP_EP_NORMAL_MNVL=1 -e ROCSHMEM_HEAP_SIZE=3737418240"
    TEST=./test_intranode.py; TAIL="" ;;
  ll)
    DIR=tests; EXTRA="-e ROCSHMEM_HEAP_SIZE=4737418240"
    TEST=./test_low_latency.py; TAIL=""; PRE="unset DEEP_EP_NORMAL_MNVL; " ;;
  press)
    DIR=tests_run; EXTRA="-e ROCSHMEM_HEAP_SIZE=4737418240 -e PRESSURE_SEEDS=$SEEDS"
    TEST=./test_low_latency.py; TAIL="--pressure-test"; PRE="unset DEEP_EP_NORMAL_MNVL; " ;;
  *)
    echo "bad mode: $MODE (use normal|ll|press)" >&2; exit 2 ;;
esac

if [ "$MODE" = "press" ]; then
  LOG="$LOG_DIR/press_s${SEEDS}_rank${RANK}_$(hostname).log"
else
  LOG="$LOG_DIR/${MODE}_rank${RANK}_$(hostname).log"
fi

echo "start=$(date '+%F %T') host=$(hostname) mode=$MODE rank=$RANK seeds=$SEEDS"
# shellcheck disable=SC2086
docker exec $COMMON $EXTRA "$CONTAINER" bash -lc \
  "${PRE}cd $WORK_DIR/$DIR && timeout $TIMEOUT torchrun --nproc-per-node=1 --nnodes=$NNODES --node-rank=$RANK --master-addr=$MASTER_ADDR --master-port=$MASTER_PORT $TEST --num-processes $NPROC $TAIL" \
  > "$LOG" 2>&1
rc=$?
echo "end=$(date '+%F %T') host=$(hostname) mode=$MODE rank=$RANK exit=$rc log=$LOG"
exit $rc
