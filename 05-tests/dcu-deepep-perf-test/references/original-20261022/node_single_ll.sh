#!/bin/bash
# 单节点低延迟测试（在 p4 节点上以 root 运行）
C=$(hostname | sed 's/^p4c/deepep_c/')
WD=/public/home/USER/deepep_perf_20261022
LOG=$WD/logs/single_ll_$(hostname).log
docker exec $C bash -lc "cd $WD/tests && \
  export NCCL_IB_DISABLE=1 NCCL_SOCKET_IFNAME=eno2 GLOO_SOCKET_IFNAME=eno2 && \
  export HIP_BUFFER_EXTRA_SIZE=0 ROCSHMEM_GDR_DISABLE_XDP=1 && \
  export ROCSHMEM_HEAP_SIZE=4737418240 ROCSHMEM_IPC_MNVL=1 && \
  unset DEEP_EP_NORMAL_MNVL && \
  timeout 900 python3 test_low_latency.py --num-processes 4" > $LOG 2>&1
echo "container=$C log=$LOG exit=$?"