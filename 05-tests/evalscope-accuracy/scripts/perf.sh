#!/usr/bin/env bash
set -euo pipefail

prompt_tokens="${prompt_tokens:-32000}"
completion_tokens="${completion_tokens:-1024}"
log_path="${log_path:-evalscope-$(date +%Y%m%d-%H%M%S)-$$.log}"

evalscope perf \
  --parallel "${PARALLEL:-16}" \
  --number "${NUMBER:-64}" \
  --model "${MODEL:-DeepSeek-V4-Pro}" \
  --url "${API_URL:-http://127.0.0.1:8000/v1/chat/completions}" \
  --api openai \
  --dataset random \
  --max-tokens "${completion_tokens}" \
  --min-tokens "${completion_tokens}" \
  --prefix-length 0 \
  --min-prompt-length "${prompt_tokens}" \
  --max-prompt-length "${prompt_tokens}" \
  --tokenizer-path "${TOKENIZER_PATH:-deepseek-ai/DeepSeek-V3}" \
  --extra-args '{"ignore_eos": true}' \
  2>&1 | tee -- "${log_path}"
