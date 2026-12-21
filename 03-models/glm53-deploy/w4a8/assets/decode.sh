#!/usr/bin/env bash
set -euo pipefail

NODE_RANK="${NODE_RANK:-0}"
HOST="${HOST:?set HOST}"
DIST_INIT_HOST="${DIST_INIT_HOST:?set DIST_INIT_HOST}"
PORT="${PORT:-32026}"
MODEL_PATH="${MODEL_PATH:?set MODEL_PATH}"
SOCKET_IFNAME="${SOCKET_IFNAME:?set SOCKET_IFNAME}"
IB_DEVICES="${IB_DEVICES:-shca_0,shca_1,shca_2,shca_4}"

unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY PYTHONPATH PYTHONHOME
unset NCCL_DEBUG NCCL_DEBUG_SUBSYS NCCL_DEBUG_FILE RCCL_DEBUG RCCL_DEBUG_SUBSYS TORCH_NCCL_DEBUG
unset HIPBLASLT_LOG_LEVEL HIPBLASLT_LOG_MASK HIPBLASLT_LOG_FILE HIPBLASLT_TUNING_FILE
unset ROCBLAS_LAYER ROCBLAS_LOG_TRACE_PATH ROCBLAS_LOG_BENCH_PATH ROCBLAS_LOG_PROFILE_PATH TENSILE_DB TENSILE_DB2
unset SGLANG_SIMULATE_ACC_LEN SGLANG_SIMULATE_ACC_METHOD SGLANG_USE_FP8_W8A8_MOE

export PYTHONDONTWRITEBYTECODE=1
# HTTP keep-alive：worker 60s > router pool-idle 45s（router 先回收，避免复用已被 worker 关闭的连接）
export SGLANG_TIMEOUT_KEEP_ALIVE=60
export SGLANG_DISAGG_PREFILL_EARLY_SEND_CACHED_PREFIX=1
export SGLANG_DISAGG_STREAM_DSA_INDEX_K=1

# Devices and Python runtime
export HIP_VISIBLE_DEVICES=0,1,2,3
export PYTHONUNBUFFERED=1
export PYTHONWARNINGS=ignore
export TORCH_CPP_LOG_LEVEL=ERROR

# Network, DeepEP GDA, and Mooncake RDMA
export NCCL_SOCKET_IFNAME="${SOCKET_IFNAME}"
export GLOO_SOCKET_IFNAME="${SOCKET_IFNAME}"
export ROCSHMEM_ALLOWED_IBV_DEVICES="${IB_DEVICES}"
export ROCSHMEM_GDA_NUM_QPS_DEFAULT_CTX=288
export ROCSHMEM_IPC_MNVL=1
export ROCSHMEM_IPC_MNVL_NPES=32
export DEEPEP_ENABLE_LL_LAYERED_OPT=0
export ROCSHMEM_BACKEND=ipc
export ROCSHMEM_GDA_PROVIDER=shca
export SGLANG_DEEPEP_NUM_MAX_DISPATCH_TOKENS_PER_RANK=192
export SGLANG_DEEPEP_ZERO_COPY_COMBINE=0
export SGLANG_DISAGGREGATION_BOOTSTRAP_TIMEOUT=1200
export SGLANG_DISAGGREGATION_QUEUE_SIZE=8
export SGLANG_DISAGGREGATION_THREAD_POOL_SIZE=24
export NCCL_IB_DISABLE=0
export NCCL_IB_HCA="${IB_DEVICES}"
export ROCSHMEM_DISABLE_HDP_FLUSH=1
export MC_ENABLE_DEST_DEVICE_AFFINITY=1
export MC_TE_FILTERS="${IB_DEVICES}"
export MC_ALLOWED_IBV_DEVICES="${IB_DEVICES}"
export MC_GID_INDEX=0
export SGLANG_HOST_IP="${HOST}"
export SGLANG_DISAGGREGATION_ALL_CP_RANKS_TRANSFER=1
# AITER all-reduce transport (2026-12-18 研发反馈：3P1D 高并发下 P 端 megamoe 通信卡死，
# 加上这两个变量后压测 30 分钟未复现、性能无下降，后续方案必带)
export AITER_AR_TRANSPORT=fabric
export AITER_AR_MAX_SIZE_MB=128

# Weight loading and W4A8 BLAS tuning
export SGLANG_MOE_COPY_WEIGHT_VIEWS_BEFORE_H2D=1
export HIPBLASLT_TENSILE_LIBPATH=/opt/glm53/blas/lib/hipblaslt/library_gfx938
export HIPBLASLT_TUNING_OVERRIDE_FILE=/opt/glm53/tuning/accepted.config
export ROCBLAS_TENSILE_LIBPATH=/opt/glm53/tuning/rocblas/library_gpu6

# W4A8 kernel optimizations, 4-layer Amortized Dedup+MLS, SplitKV bypass, and VP8 Skinny
unset HCU_W4A8_EXT_DIR  # image ships hcu_w4a8_ext in site-packages
export SGLANG_HCU_DEDUP_MLA_DECODE=1
export SGLANG_HCU_DEDUP_MLA_MIN_M=36
export SGLANG_HCU_DEDUP_MLA_MAX_M=192
export FLASH_MLA_SPARSE_DECODE_DISABLE_SPLITKV=1
export SGLANG_HCU_DSA_DELTA_STATE="${SGLANG_HCU_DSA_DELTA_STATE:-0}"
export SGLANG_HCU_DRAFT_VP_SKINNY=1
export SGLANG_HCU_DRAFT_VP_SLICE_ROWS=0

# W4A8 kernel optimizations and AITER VP gather
export SGLANG_USE_LIGHTOP=1
export SGLANG_ROCM_USE_AITER_MOE=0
export SGLANG_USE_LIGHTOP_W4A8_MARLIN_MOE=0
export SGLANG_USE_W4A8_MASKED_HIPC=1
export W8A8_SUPPORT_METHODS=3
export SGLANG_OPT_USE_TOPK_V2=0
export SGLANG_ENABLE_HCU_CONCAT_MLA_ABSORB_Q=1
export SGLANG_DSA_HCU_LIGHTOP_MASK_TOPK=1
export LIGHTOP_SPARSE_MQA_GROUP6_ROWS_PER_CTA=3
export SGLANG_GLM_OPT_DECODE=1
export SGLANG_GLM_HCU_GEMM=1
export SGLANG_LIGHTOP_FUSION_PHASES=verify,draft_decode,draft_extend
export SGLANG_HCU_OPT_MQA_TOPK=1
export SGLANG_HCU_ROPE_MAX_THREADS=2048
export SGLANG_HCU_MLA_QCAT=1
export SGLANG_HCU_DRAFT_CONCAT=1
export SGLANG_HCU_DRAFT_VP_AITER_GATHER=1
export SGLANG_HCU_FUSED_GATE=1
export SGLANG_HCU_PERSISTENT_EP_ACT=1
export SGLANG_HCU_FUSED_SILU_QUANT=1
export SGLANG_HCU_FUSED_INT8_NORM_QUANT=1
export SGLANG_LIGHTOP_KVALLOC_KERNEL=1

# Scheduling and DTK runtime
export SGLANG_ROCM_USE_MULTI_STREAM=0
export SGLANG_SCHEDULER_SKIP_ALL_GATHER=1
export SGLANG_NCCL_ALL_GATHER_IN_OVERLAP_SCHEDULER_SYNC_BATCH=1
export SGLANG_UVICORN_WORKER_HEALTHCHECK_TIMEOUT=120
# 文档 4.3：关闭 /health 触发的 1-token 推理，消除每 30s 一次 2.93s 全池广播阻塞
export SGLANG_ENABLE_HEALTH_ENDPOINT_GENERATION=0

# DeepEP tuning (BW1300_LC 64 CU, num_sms 48 = 75%).
# Override with DEEPEP_CONFIG=/path/to/your.json when needed.
DEEPEP_CFG="${DEEPEP_CONFIG:-/tmp/deepep_cfg48.json}"
if [ ! -s "$DEEPEP_CFG" ]; then
cat > "$DEEPEP_CFG" <<'DEEPEP_JSON'
{"normal_dispatch": {"num_sms": 48, "num_max_nvl_chunked_send_tokens": 6, "num_max_nvl_chunked_recv_tokens": 256, "num_max_rdma_chunked_send_tokens": 6, "num_max_rdma_chunked_recv_tokens": 128}, "normal_combine": {"num_sms": 48, "num_max_nvl_chunked_send_tokens": 4, "num_max_nvl_chunked_recv_tokens": 256, "num_max_rdma_chunked_send_tokens": 6, "num_max_rdma_chunked_recv_tokens": 128}}
DEEPEP_JSON
fi
export ALLREDUCE_STREAM_WITH_COMPUTE=1
export HIP_KERNEL_EVENT_SYSTENFENCE=1
export GLIBC_TUNABLES=glibc.rtld.optional_static_tls=0x40000
export HIP_KERNEL_BATCH_CEILING=100
export GPU_FORCE_BLIT_COPY_SIZE=16
export HSA_KERNARG_POOL_SIZE=8388608
export ROC_AQL_QUEUE_SIZE=131072
export HIP_BUFFER_EXTRA_SIZE=0
export HIP_GRAPH_ACCUMULATE_DISPATCH=1
export HIP_GRAPH_USE_CMD_CACHE=1
export GPU_MAX_HW_QUEUES=3

export SGLANG_HCU_EXACT_TOPK_HYBRID=0
export SGLANG_HCU_EXACT_TOPK_VERIFY_CALLS=0

exec python3 -m sglang.launch_server \
  --model-path "${MODEL_PATH}" \
  --trust-remote-code \
  --host 0.0.0.0 \
  --port "${PORT}" \
  --dist-init-addr "${DIST_INIT_HOST}:${DIST_PORT:?set DIST_PORT}" \
  --nnodes 4 \
  --node-rank "${NODE_RANK}" \
  --tp-size 16 \
  --moe-dense-tp-size 1 \
  --dp-size 16 \
  --ep-size 16 \
  --enable-dp-attention \
  --moe-a2a-backend deepep \
  --enable-dp-lm-head \
  --deepep-mode low_latency \
  --deepep-config "${DEEPEP_CFG}" \
  --context-length 1048576 \
  --page-size 64 \
  --nsa-prefill-backend flashmla_auto \
  --nsa-decode-backend flashmla_kv \
  --quantization slimquant_w4a8_marlin \
  --dtype bfloat16 \
  --dist-timeout 10000 \
  --watchdog-timeout 3600 \
  --kv-cache-dtype fp8_e4m3 \
  --mem-fraction-static 0.88 \
  --chunked-prefill-size -1 \
  --cuda-graph-max-bs 32 \
  --max-running-requests 256 \
  --reasoning-parser glm45 \
  --tool-call-parser glm47 \
  --speculative-algorithm EAGLE \
  --speculative-num-steps 5 \
  --speculative-eagle-topk 1 \
  --speculative-num-draft-tokens 6 \
  --speculative-draft-lm-head-vp-size 4 \
  --tokenizer-worker-num 8 \
  --enable-metrics \
  --extra-metric-labels "${EXTRA_METRIC_LABELS:?set EXTRA_METRIC_LABELS}" \
  --enable-cache-report \
  --disaggregation-mode decode \
  --disable-radix-cache \
  --disaggregation-transfer-backend mooncake \
  --disaggregation-ib-device "${IB_DEVICES}" \
  --load-balance-method round_robin
