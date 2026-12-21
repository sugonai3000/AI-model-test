#!/bin/bash
# 用法: node_run.sh <normal|ll|press> <node-rank> [seeds]
set -u
MODE=${1:?mode}
RANK=${2:?rank}
SEEDS=${3:-100}
C=$(hostname | sed 's/^p4c/deepep_c/')
WD=/public/home/USER/deepep_perf_20261022
COMMON="-e NCCL_IB_DISABLE=1 -e NCCL_SOCKET_IFNAME=eno2 -e GLOO_SOCKET_IFNAME=eno2 -e HIP_BUFFER_EXTRA_SIZE=0 -e ROCSHMEM_GDR_DISABLE_XDP=1 -e ROCSHMEM_MAX_NUM_CONTEXTS=48 -e ROCSHMEM_IPC_MNVL=1"
case "$MODE" in
  normal) DIR=tests; EXTRA="-e DEEP_EP_NORMAL_MNVL=1 -e ROCSHMEM_HEAP_SIZE=3737418240"; TEST=./test_intranode.py; TAIL="";;
  ll)     DIR=tests; EXTRA="-e ROCSHMEM_HEAP_SIZE=4737418240"; TEST=./test_low_latency.py; TAIL="";;
  press)  DIR=tests_run; EXTRA="-e ROCSHMEM_HEAP_SIZE=4737418240 -e PRESSURE_SEEDS=$SEEDS"; TEST=./test_low_latency.py; TAIL="--pressure-test";;
  *) echo "bad mode: $MODE"; exit 2;;
esac
if [ "$MODE" = "press" ]; then LOG=$WD/logs/press_s${SEEDS}_rank${RANK}_$(hostname).log
else LOG=$WD/logs/${MODE}_rank${RANK}_$(hostname).log; fi
echo "start=$(date '+%F %T') host=$(hostname) mode=$MODE rank=$RANK seeds=$SEEDS"
docker exec $COMMON $EXTRA $C bash -lc "cd $WD/$DIR && timeout 21600 torchrun --nproc-per-node=1 --nnodes=2 --node-rank=$RANK --master-addr=1.2.3.4 --master-port=4456 $TEST --num-processes 4 $TAIL" > $LOG 2>&1
rc=$?
echo "end=$(date '+%F %T') host=$(hostname) mode=$MODE rank=$RANK exit=$rc log=$LOG"