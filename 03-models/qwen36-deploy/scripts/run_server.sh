#!/usr/bin/env bash
set -euo pipefail

export SGLANG_ENABLE_SPEC_V2="${SGLANG_ENABLE_SPEC_V2:-1}"
export SGLANG_USE_FUSED_TOPK_SOFTMAX="${SGLANG_USE_FUSED_TOPK_SOFTMAX:-1}"
export SGLANG_USE_LIGHTOP="${SGLANG_USE_LIGHTOP:-1}"
export SGLANG_USE_CAUSAL_CONV1D="${SGLANG_USE_CAUSAL_CONV1D:-1}"
export SGLANG_USE_AITER_LINEAR_ATTN="${SGLANG_USE_AITER_LINEAR_ATTN:-1}"
export SGLANG_USE_MODELSCOPE="${SGLANG_USE_MODELSCOPE:-1}"
export SGLANG_ROCM_USE_AITER_MOE="${SGLANG_ROCM_USE_AITER_MOE:-1}"

export HIP_VISIBLE_DEVICES="${HIP_VISIBLE_DEVICES:-0}"

MODEL_PATH="${MODEL_PATH:-/public/ai_data/model/Qwen3.6-35B-A3B-FP8}"
SERVED_MODEL_NAME="${SERVED_MODEL_NAME:-Qwen3.6-35B-A3B-Channel-FP8-w8a8}"
PORT="${PORT:-30000}"
TP_SIZE="${TP_SIZE:-1}"
DISABLE_RADIX_CACHE="${DISABLE_RADIX_CACHE:-0}"

RADIX_ARGS=()
if [ "$DISABLE_RADIX_CACHE" -eq 1 ]; then
    RADIX_ARGS=(--disable-radix-cache)
fi

exec sglang serve \
    --model-path "${MODEL_PATH}" \
    --served-model-name "${SERVED_MODEL_NAME}" \
    --host 0.0.0.0 \
    --port "${PORT}" \
    --dtype bfloat16 \
    --attention-backend fa3 \
    --mm-attention-backend fa3 \
    --mem-fraction-static 0.9 \
    --page-size 64 \
    --tp-size "${TP_SIZE}" \
    --pp-size 1 \
    --trust-remote-code \
    --speculative-algorithm EAGLE \
    --speculative-num-steps 3 \
    --speculative-eagle-topk 1 \
    --speculative-num-draft-tokens 4 \
    --mamba-radix-cache-strategy extra_buffer \
    --chunked-prefill-size 16384 \
    --kv-cache-dtype fp8_e4m3 \
    --enable-metrics \
    --enable-cache-report \
    "${RADIX_ARGS[@]}" \
    --tool-call-parser qwen3_coder \
    --reasoning-parser qwen3
