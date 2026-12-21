#!/usr/bin/env bash
set -euo pipefail

cfg="${1:-cfg_main.py}"
[[ -f "$cfg" ]] || { echo "Missing AISBench config: $cfg" >&2; exit 2; }
batch="${BATCH_SIZE:-46}"
work_dir="${WORK_DIR:-./pressure/out_c${batch}_$(date +%Y%m%d-%H%M%S)_$$}"

ais_bench "$cfg" \
  --mode perf \
  --path "${MODEL_PATH:-/public/ai_data/model/GLM-5.3-Channel-FP8-w8a8-1015}" \
  --model-name "${MODEL_NAME:-glm5.3-fp8}" \
  --host-ip "${HOST_IP:?Set HOST_IP to the approved service address}" \
  --host-port "${HOST_PORT:-19923}" \
  --api-key "EMPTY" \
  --max-out-len "${MAX_OUT_LEN:-1024}" \
  --batch-size "$batch" \
  --request-rate "${REQUEST_RATE:-0}" \
  --generation-kwargs '{"temperature":0,"top_p":1,"seed":0,"ignore_eos":true}' \
  --pressure --pressure-time "${PRESSURE_TIME:-2130}" \
  --num-warmups "${NUM_WARMUPS:-20}" \
  --summarizer stable_stage \
  --work-dir "$work_dir"
