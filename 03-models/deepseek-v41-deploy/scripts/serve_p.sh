#!/bin/bash
# DeepSeek-V4.1-Flash-1017 · PREFILL 段（tp8 / ep8 / cp8，2 节点）
# pod 内执行：bash serve_p.sh [--dry-run]
# 前缀缓存默认开；NO_RADIX=1 关（SGLang radix cache）
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/config.env"
CONF=${CONF:-$DIR/node.conf}

DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1

export MODEL_PATH MODEL_NAME
export OMP_NUM_THREADS=4
export OPENBLAS_NUM_THREADS=1
export HIP_VISIBLE_DEVICES=0,1,2,3

# ---------------- 算子开关 ----------------
export SGLANG_OPT_SWIGLU_CLAMP_FUSION=false
export SGLANG_USE_AITER_AG=0
export SGLANG_ROCM_USE_AITER_MOE=0
export SGLANG_USE_LIGHTOP=1
export SGLANG_USE_LIGHTOP_GROUP_FP8_QUANT=1
export SGLANG_USE_FP8_W8A8_MOE=1
export SGLANG_USE_DEEPGEMM_MOE=1
export SGLANG_USE_DPSKV4_LIGHTOP_QUANT_K_CACHE=1
export SGLANG_USE_DPSKV4_LIGHTOP_RMSNORM=1
export SGLANG_DSV4_SPLIT_PREFILL_DECODE_MLA=1
export SGLANG_OPT_FLASHMLA_SPARSE_PREFILL=1
export SGLANG_USE_LIGHTOP_PAGED_MQA_LOGITS_FP4=1
export SGLANG_USE_LIGHTOP_DSV41_PAGED_INDEXER=1
export SGLANG_USE_LIGHTOP_EP_MOE_ALIGN=1
export SGLANG_USE_LIGHTOP_EP_SCATTER=1
export SGLANG_USE_LIGHTOP_EP_GATHER=1
export SGLANG_USE_LIGHTOP_TOPK_IDS_POSTPROCESS=1
export SGLANG_DSV41_PAGED_MQA_LOGITS_FREE_MEM_FRACTION=${MQA_FRAC:-0.1}

# ---------------- 网络 / RDMA ----------------
export NCCL_SOCKET_IFNAME="$SOCKET_IF"
export GLOO_SOCKET_IFNAME="$SOCKET_IF"
export NCCL_MIN_NCHANNELS=32
export NCCL_MAX_NCHANNELS=32
export NCCL_IB_HCA="$IB_HCA"
export UCX_NET_DEVICES="$IB_HCA"
export MC_ALLOWED_IBV_DEVICES="$IB_DEVS"
export ROCSHMEM_ALLOWED_IBV_DEVICES="$IB_DEVS"
export MC_ENABLE_DEST_DEVICE_AFFINITY=1
export ROCSHMEM_IPC_MNVL=1
export DEEP_EP_NORMAL_MNVL=1
export ROCSHMEM_DISABLE_HDP_FLUSH=1
export ROCSHMEM_GDA_NUM_QPS_DEFAULT_CTX=288
export ROCSHMEM_GDR_DISABLE_XDP=1
export SGLANG_DISAGGREGATION_BOOTSTRAP_TIMEOUT=1200
export SGLANG_ENABLE_HEALTH_ENDPOINT_GENERATION=0
export SGLANG_DEEPEP_NUM_MAX_DISPATCH_TOKENS_PER_RANK=256
export SGLANG_RAGGED_VERIFY_MODE=static

# ---------------- 拓扑 ----------------
HOST_IP=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E "^${IP_PREFIX:-172\.20}\." | head -1)
[ -z "$HOST_IP" ] && HOST_IP=$(hostname -i 2>/dev/null | awk '{print $1}')
LINE=$(awk -v ip="$HOST_IP" '$NF==ip && $1=="P"{print; exit}' "$CONF")
INST=$(echo "$LINE" | awk '{print $2}')
if [ -z "$INST" ]; then
  echo "[FATAL] $HOST_IP 不在 $CONF 的 P 列表里"; exit 2
fi
MASTER_IP=$(awk -v i="$INST" '$1=="P" && $2==i{print $3; exit}' "$CONF")
RANK=$(awk -v i="$INST" '$1=="P" && $2==i{print $3}' "$CONF" | grep -nxF "$HOST_IP" | cut -d: -f1)
[ -n "$RANK" ] && RANK=$((RANK-1))
NODES=$(awk -v i="$INST" '$1=="P" && $2==i{c++} END{print c+0}' "$CONF")
if [ -z "$MASTER_IP" ] || [ -z "$RANK" ] || [ "$RANK" -lt 0 ] || [ "$NODES" -lt 1 ]; then
  echo "[FATAL] 拓扑解析异常 master=$MASTER_IP rank=$RANK nodes=$NODES"; exit 2
fi
echo "P  HOST_IP=$HOST_IP MASTER=$MASTER_IP RANK=$RANK/$NODES IB=$IB_DEVS"

# ---------------- 档位 ----------------
RC=""
[ "${NO_RADIX:-0}" != 0 ] && RC="--disable-radix-cache"

DLY="--enable-prefill-delayer --prefill-delayer-max-delay-passes ${DLY_PASSES:-4}"
[ "${DELAYER:-1}" = 0 ] && DLY=""
OV=""
[ "${SBO:-1}" != 0 ] && OV="--enable-single-batch-overlap"

LOG_DIR=${LOG_DIR:-$DIR/logs}
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/p_${HOST_IP}_$(date +%Y%m%d_%H%M%S).log"
echo "LOG=$LOG"

option=""
option+=" --disaggregation-mode prefill --disaggregation-ib-device $IB_DEVS"
option+=" --disaggregation-transfer-backend mooncake"
option+=" --disaggregation-bootstrap-port $BOOTSTRAP_PORT"
option+=" --disable-cuda-graph"
option+=" --dist-init-addr $MASTER_IP:$DIST_PORT --nnodes $NODES --node-rank $RANK"
option+=" --attn-cp-size 8 --enable-prefill-cp --cp-strategy interleave"
option+=" --nsa-prefill-cp-mode round-robin-split --enable-nsa-prefill-context-parallel"
option+=" --enable-cp-cache-layer-split"
option+=" --swa-full-tokens-ratio 0.1"
option+=" $RC"

set -- $option

set -- "$@" \
    --model-path "$MODEL_PATH" \
    --served-model-name "$MODEL_NAME" \
    --tp-size 8 \
    --ep 8 \
    --moe-a2a-backend deepep \
    --deepep-mode normal \
    --deepep-config "$DEEPEP_CONFIG" \
    --moe-runner-backend deep_gemm \
    --host 0.0.0.0 \
    --port "$API_PORT" \
    --mem-fraction-static "$P_MEM" \
    --context-length "$CONTEXT_LENGTH" \
    --chunked-prefill-size "$CHUNK" \
    --max-running-requests "$P_MAXRUN" \
    --cuda-graph-backend-prefill disabled \
    --speculative-algorithm DSPARK \
    --speculative-dspark-block-size "${DSPARK_BS:-5}" \
    --speculative-moe-a2a-backend deepep \
    --speculative-moe-runner-backend deep_gemm \
    --reasoning-parser auto \
    --tool-call-parser auto \
    --dist-timeout 10000 \
    --watchdog-timeout 3600 \
    --enable-metrics \
    --enable-cache-report \
    --model-loader-extra-config '{"enable_multithread_load": "true","num_threads": 64}' \
    --trust-remote-code

if [ "$DRY" = 1 ]; then printf '%q ' "${SGLANG_BIN:-sglang}" serve "$@"; echo; exit 0; fi
"${SGLANG_BIN:-sglang}" serve "$@" 2>&1 | tee "$LOG"
