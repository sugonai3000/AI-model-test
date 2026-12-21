#!/usr/bin/env bash
set -euo pipefail

prompt_tokens="${prompt_tokens:-1024}"
completion_tokens="${completion_tokens:-1024}"
batch="${batch:-1}"
log_path="${log_path:-vllm-$(date +%Y%m%d-%H%M%S)-$$.log}"

vllm bench serve \
  --backend vllm \
  --base-url "${BASE_URL:-http://localhost:8003}" \
  --model "${MODEL:-/models/}" \
  --served-model-name "${SERVED_MODEL_NAME:-qwen3-235b-9-20000}" \
  --trust-remote-code \
  --dataset-name random \
  --ignore-eos \
  --random-input-len "${prompt_tokens}" \
  --random-output-len "${completion_tokens}" \
  --num-prompts "${batch}" \
  --temperature 0 \
  --seed 0 \
  2>&1 | tee -- "${log_path}"
