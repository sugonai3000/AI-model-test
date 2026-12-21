#!/usr/bin/env bash
# Step5 混部（decode 优先）· 单实例 4 节点 × 4 卡 = tp4 / dp4 / ep16
# 容器内执行：NODE_RANK=0|1|2|3 bash serve.sh [--dry-run]
# PC=1 开前缀缓存（混部可用，命中率实测 62–75%），PC=0 关闭
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$DIR"

# 必须先清容器遗留变量，再读 config：否则 unset 会把 config 里的 EP_FUSED_MOE_* 也删掉。
# 不清会出两个问题：
#   1) CUDA_VISIBLE_DEVICES 与 HIP_VISIBLE_DEVICES 并存，卡序错乱
#   2) 上一轮 PD/混部残留的 HCU_STEP5_* 覆盖本轮配置，DP 握手卡到 5 分钟超时
for _v in $(compgen -v); do
  case "$_v" in
    HCU_STEP5_*|VLLM_HCU_STEP5_*|VLLM_STEP5_*|VLLM_STEP4_*|HCU_DP_MOE_*|HCU_DBO_*|HCU_MTP_*|HCU_SHARED_EXPERTS_*|HCU_STATIC_EPLB_*|EP_FUSED_MOE_*|HCU_EP_DIRECT_SUM)
      unset "$_v" ;;
  esac
done
unset PYTHONPATH LD_PRELOAD LD_AUDIT VLLM_PLUGINS
unset HIPBLASLT_TUNING_OVERRIDE_FILE ROCBLAS_TENSILE_LIBPATH
unset VLLM_USE_DEEP_GEMM VLLM_MOE_USE_DEEP_GEMM DEEP_EP_NORMAL_MNVL VLLM_DEEPEP_BUFFER_SIZE_MB
unset VLLM_HCU_EP_FUSED_MOE VLLM_HCU_EP_FUSED_COMBINE VLLM_HCU_DP_CUSTOM_AG VLLM_HCU_DP_PACKED_AG
unset VLLM_HCU_SHARED_EXPERTS_EARLY_LAUNCH VLLM_HCU_HOST_SEQ_LENS
unset NCCL_TOPO_FILE NCCL_IB_DISABLE NCCL_MIN_NCHANNELS NCCL_MAX_NCHANNELS
unset NCCL_SOCKET_IFNAME GLOO_SOCKET_IFNAME VLLM_HOST_IP
unset CUDA_VISIBLE_DEVICES ROCR_VISIBLE_DEVICES HIP_VISIBLE_DEVICES

. "$DIR/config.env"

DRY=0; [[ "${1:-}" == --dry-run ]] && DRY=1
: "${NODE_RANK:?NODE_RANK 未设置：0..3}"
PC=${PC:-0}
TOOL=${TOOL:-1}
MODE=${MODE:-perf}

HEAD_IP=${IPS[0]}
NODE_IP=${IPS[$NODE_RANK]}
STATE_DIR="$LOG_ROOT/state/$NODE_IP"
CACHE_DIR="$CACHE_BASE/$NODE_IP"

# 运行时路径：省掉任何一条，DP 握手都会因 ipc 路径异常卡到 5 分钟超时
export TMPDIR="$CACHE_DIR/tmp"
export XDG_CACHE_HOME="$CACHE_DIR"
export VLLM_CACHE_ROOT="$CACHE_DIR/vllm"
export TORCHINDUCTOR_CACHE_DIR="$CACHE_DIR/torchinductor"
export TRITON_CACHE_DIR="$CACHE_DIR/triton"
export NUMBA_CACHE_DIR="$CACHE_DIR/numba"
mkdir -p "$STATE_DIR" "$LOG_ROOT/logs" "$TMPDIR" "$VLLM_CACHE_ROOT" \
         "$TORCHINDUCTOR_CACHE_DIR" "$TRITON_CACHE_DIR" "$NUMBA_CACHE_DIR"

# worker 必须用 spawn：同容器内有多个数值库时 fork 会死锁
export VLLM_WORKER_MULTIPROC_METHOD=spawn
export VLLM_NO_USAGE_STATS=1
export VLLM_LOGGING_LEVEL=${VLLM_LOGGING_LEVEL:-INFO}

# 可选外部路径与日志配置（留空则用默认）
[[ -n "${EXTRA_PYTHONPATH:-}" ]] && export PYTHONPATH="$EXTRA_PYTHONPATH:${PYTHONPATH:-}"
[[ -n "${PD_LOGGING_CONFIG:-}" && -r "${PD_LOGGING_CONFIG}" ]] && export VLLM_LOGGING_CONFIG_PATH="$PD_LOGGING_CONFIG"

# ---------------- 算子 / 通信环境 ----------------
# IFACE=auto：按默认路由探测通信网卡（容器是 host 网络，容器内外一致）
# 探测失败会让 DP 握手直接超时，所以探测不到就报错退出，不静默用错网卡
if [[ "${IFACE:-}" == auto || -z "${IFACE:-}" ]]; then
  IFACE=$(ip -o -4 route show default 2>/dev/null | awk '{print $5; exit}') || true
  if [[ -z "$IFACE" ]]; then
    IFACE=$(ip -o -4 addr show scope global 2>/dev/null | awk '{print $2; exit}') || true
  fi
  if [[ -z "$IFACE" ]]; then
    echo "[serve] 无法自动探测通信网卡，请在 config.env 里显式写 IFACE=<网卡名>" >&2
    exit 1
  fi
  echo "[serve] IFACE=auto 探测到 $IFACE"
fi
export HIP_VISIBLE_DEVICES=0,1,2,3
export VLLM_HOST_IP="$NODE_IP"
export NCCL_SOCKET_IFNAME="$IFACE" GLOO_SOCKET_IFNAME="$IFACE"
export HSA_FORCE_FINE_GRAIN_PCIE=1
export OMP_NUM_THREADS=1
export GPU_MAX_HW_QUEUES=4
export VLLM_HCU_USE_CUSTOM_OPS=1
export VLLM_USE_V2_MODEL_RUNNER=1
export VLLM_HCU_USE_CUSTOM_QUANTIZATION_GEMM=1
export VLLM_HCU_USE_FUSE_MOE_GATE=1
export VLLM_HCU_USE_FLASH_ATTN=1
export VLLM_HCU_USE_FLASH_ATTN_UNIFIED=1
export VLLM_HCU_USE_FLASH_ATTN_VARLEN=0
export VLLM_USE_PD_SPLIT=1
export VLLM_HCU_USE_LIGHTOP_EP_SCATTER=1
export VLLM_HCU_USE_CUSTOM_SILU_AND_MUL=1
export VLLM_HCU_USE_CUSTOM_GEMMA_RMS_NORM=1
export VLLM_ROCM_USE_AITER_MOE=1
export VLLM_USE_FLASH_ATTN_FP8=1
export VLLM_HCU_USE_LIGHTOP_MOE_ALIGN=1
export FA_DECODE_NUM_SPLITS=2
export VLLM_SHARED_EXPERTS_STREAM_TOKEN_THRESHOLD=0
export VLLM_HCU_STEP5_FP8_DENSE=1
export VLLM_HCU_STEP5_FP8_BF16_MOE=1
export VLLM_HCU_STEP5_SWA_FUSED_QK=1
export VLLM_HCU_STEP5_FUSED_GATE=1
export VLLM_HCU_TRITON_TOKEN_FP8_QUANT=1
export VLLM_HCU_STEP5_QKV_INDEXER=1
export VLLM_HCU_PIN_MEMORY=1
export HIP_FORCE_DEV_KERNARG=1
export VLLM_ENGINE_READY_TIMEOUT_S=3600
export VLLM_EXECUTE_MODEL_TIMEOUT_SECONDS="$EXECUTE_TIMEOUT"
export VLLM_STEP4_DSA_FLASH_ATTN=prefill,decode

export VLLM_HCU_EP_FUSED_MOE=1
export VLLM_HCU_EP_FUSED_COMBINE=1
export HCU_STEP5_EXPERT_GRID=1
export HCU_STEP5_BOUNDED_EP_WORKSPACE=1
export EP_FUSED_MOE_CHUNK=32768
export VLLM_HCU_DP_CUSTOM_AG=0
export VLLM_HCU_DP_PACKED_AG=1
export HCU_STEP5_DP_FABRIC=1
export HCU_STEP5_ROUTER_SHARED_MAX_M=64
export VLLM_HCU_HOST_SEQ_LENS=1
export VLLM_STEP4_DSA_GRAPH_REGIONS="$GRAPH_REGIONS"
export HCU_STEP5_CONTEXT_GRAPH_REGIONS="$GRAPH_REGIONS"
export HCU_MTP_PREFILL_TAIL=1536
export HCU_SHARED_EXPERTS_STREAM_MIN_TOKENS=64

export HCU_DBO_MIN_TOKENS=0
export HCU_DP_MOE_PIPE_MIN_TOKENS=0
export HCU_DP_MOE_PIPE_UNIFORM=0
export HCU_EP_DIRECT_SUM=0
export HCU_STEP5_DENSE_TUNING=0
export HCU_STEP5_PREFILL_ASM_G1=0
export HCU_STEP5_PREFILL_G2=0
export HCU_STEP5_FUSED_ROUTER_STREAM=0
export VLLM_HCU_SHARED_EXPERTS_EARLY_LAUNCH=0

export EP_FUSED_MOE_TABLE="$EP_FUSED_MOE_TABLE"
export VLLM_STEP5_EXPERT_PLACEMENT="$EXPERT_PLACEMENT"

ROLE_ARGS=(--api-server-count 1)
if [[ "$NODE_RANK" != 0 ]]; then
  ROLE_ARGS=(--headless --data-parallel-start-rank "$NODE_RANK")
fi

if [[ "$PC" == 1 ]]; then PC_ARG=--enable-prefix-caching; else PC_ARG=--no-enable-prefix-caching; fi
TOOL_ARGS=()
if [[ "$TOOL" == 1 ]]; then
  TOOL_ARGS=(--enable-auto-tool-choice --tool-call-parser step3p5)
fi

# 性能档用 synthetic 固定接受率，精度档用标准拒绝采样。
# 两个字段必须同时出现或同时缺席：rates 非空而 method 不是 synthetic 会 ValueError。
if [[ "$MODE" == perf ]]; then
  SPEC="{\"method\":\"mtp\",\"num_speculative_tokens\":3,\"rejection_sample_method\":\"synthetic\",\"synthetic_acceptance_rates\":[$SYNTH_RATES],\"use_local_argmax_reduction\":true}"
elif [[ "$MODE" == acc ]]; then
  SPEC='{"method":"mtp","num_speculative_tokens":3,"use_local_argmax_reduction":true}'
else
  echo "MODE 只能是 perf 或 acc，当前: $MODE" >&2; exit 2
fi

CMD=(vllm serve "$MODEL_DIR" \
  --tokenizer "$TOKENIZER_DIR" \
  --served-model-name step5 \
  --reasoning-parser step3p5 \
  "${TOOL_ARGS[@]}" \
  --host 0.0.0.0 --port "$API_PORT" \
  --tensor-parallel-size 4 \
  --data-parallel-size 4 \
  --data-parallel-size-local 1 \
  --data-parallel-address "$HEAD_IP" \
  --data-parallel-rpc-port "$RPC_PORT" \
  --distributed-executor-backend mp \
  --enable-expert-parallel \
  --all2all-backend allgather_reducescatter \
  --moe-backend auto \
  --max-num-batched-tokens "$BATCH_TOKENS" \
  --compilation-config '{"mode":3,"cudagraph_mode":"FULL_AND_PIECEWISE","custom_ops":["+swiglustep_and_mul","+sparse_attn_indexer","none"],"compile_sizes":[16,64],"max_cudagraph_capture_size":128}' \
  --cudagraph-metrics \
  --max-model-len "$MAX_MODEL_LEN" \
  --max-num-seqs "$MAX_NUM_SEQS" \
  "$PC_ARG" \
  --kv-cache-dtype fp8_e4m3 \
  --limit-mm-per-prompt '{"image":0}' \
  --gpu-memory-utilization "$GPU_MEM_UTIL" \
  --speculative-config "$SPEC" \
  --additional-config '{"hcu":{"hcu_flash_attn_mode":"cutlass"}}' \
  "${ROLE_ARGS[@]}")

if [[ "$DRY" == 1 ]]; then printf '%q ' "${CMD[@]}"; printf '\n'; exit 0; fi

LOG="$LOG_ROOT/logs/$(date +%Y%m%d-%H%M%S)-r${NODE_RANK}.log"
printf '%s\n' "$$" > "$STATE_DIR/service.pid"
printf '%s\n' "$LOG" > "$STATE_DIR/log.path"
printf '%q ' "${CMD[@]}" > "$STATE_DIR/command.txt"; printf '\n' >> "$STATE_DIR/command.txt"
ulimit -l unlimited
exec "${CMD[@]}" >> "$LOG" 2>&1
