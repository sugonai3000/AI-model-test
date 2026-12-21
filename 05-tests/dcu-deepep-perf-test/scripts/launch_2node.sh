#!/usr/bin/env bash
# 在 head 节点执行：并发在两节点跑同一模式（normal | ll | press）
# 用法: NODE0=p4c8 NODE1=p4c9 MASTER_ADDR=1.2.3.4 WORK_DIR=<共享目录> \
#         bash launch_2node.sh <normal|ll|press> [seeds]
# 前置: node_run.sh 已在 $WORK_DIR/node_run.sh（共享目录，两节点可见）；head 可免密 SSH 到两节点
# 可选: SSH="sudo ssh -o ..." 覆盖默认 ssh 命令；PORT=4456 NNODES=2 NPROC=4 IFACE=eno2
set -u

MODE=${1:?mode: normal|ll|press}
SEEDS=${2:-20}

NODE0="${NODE0:?必须指定 NODE0（node-rank=0 的节点主机名）}"
NODE1="${NODE1:?必须指定 NODE1（node-rank=1 的节点主机名）}"
WORK_DIR="${WORK_DIR:?必须指定 WORK_DIR（共享路径）}"
MASTER_ADDR="${MASTER_ADDR:?必须指定 MASTER_ADDR（节点0 通信网卡 IP）}"

MASTER_PORT="${MASTER_PORT:-4456}"
NNODES="${NNODES:-2}"
NPROC="${NPROC:-4}"
IFACE="${IFACE:-eno2}"
SSH="${SSH:-ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o LogLevel=ERROR}"

ENVSTR="WORK_DIR=$WORK_DIR MASTER_ADDR=$MASTER_ADDR MASTER_PORT=$MASTER_PORT NNODES=$NNODES NPROC=$NPROC IFACE=$IFACE"

# shellcheck disable=SC2086
$SSH "$NODE0" "$ENVSTR bash $WORK_DIR/node_run.sh $MODE 0 $SEEDS" > "/tmp/launch_${MODE}_0.out" 2>&1 &
P1=$!
# shellcheck disable=SC2086
$SSH "$NODE1" "$ENVSTR bash $WORK_DIR/node_run.sh $MODE 1 $SEEDS" > "/tmp/launch_${MODE}_1.out" 2>&1 &
P2=$!

wait "$P1"; R1=$?
wait "$P2"; R2=$?

echo "=== launch result: node0($NODE0)=$R1 node1($NODE1)=$R2 ==="
cat "/tmp/launch_${MODE}_0.out" "/tmp/launch_${MODE}_1.out"
exit $(( R1 || R2 ))
