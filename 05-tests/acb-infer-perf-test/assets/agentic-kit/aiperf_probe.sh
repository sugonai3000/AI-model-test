#!/usr/bin/env bash
# 手动复现 ACB 生成的 aiperf 命令，拿到未被 rich 框截断的完整报错
export HF_HOME=/public/home/USER/1030/agentic-hf-cache
export HF_DATASETS_OFFLINE=1
unset HF_HUB_OFFLINE TRANSFORMERS_OFFLINE
export AIPERF_DATASET_CONFIGURATION_TIMEOUT=1800
export AIPERF_SERVICE_PROFILE_CONFIGURE_TIMEOUT=1800

V=/public/home/USER/1030/agentic-env/bin
OUT=/tmp/agtest
rm -rf "$OUT"

$V/aiperf profile \
  --scenario inferencex-agentx-mvp \
  --url http://1.2.3.4:9922 \
  --endpoint /v1/chat/completions \
  --endpoint-type chat \
  --model glm5.3-fp8 \
  --tokenizer /public/home/USER/1030/tokenizer \
  --tokenizer-trust-remote-code \
  --streaming \
  --concurrency 1 \
  --benchmark-duration 30 \
  --random-seed 42 \
  --stats-interval 30 \
  --trajectory-start-min-ratio 0.25 \
  --trajectory-start-max-ratio 0.75 \
  --warmup-requests-per-lane 2 \
  --warmup-grace-period 600 \
  --trace-idle-gap-cap-seconds 300 \
  --failed-request-threshold 0.05 \
  --use-server-token-count \
  --no-gpu-telemetry \
  --num-dataset-entries 393 \
  --slice-duration 1.0 \
  --public-dataset semianalysis_cc_traces_weka_062126_256k \
  --max-context-length 131072 \
  --unsafe-override \
  --output-artifact-dir "$OUT" 2>&1 | tail -40
echo "rc=${PIPESTATUS[0]}"
