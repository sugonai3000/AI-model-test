#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

PROMPT_TOKENS=${PROMPT_TOKENS:-65536}
COMPLETION_TOKENS=${COMPLETION_TOKENS:-2048}
NUM_PROMPTS=${NUM_PROMPTS:-750}
MAX_CONCURRENCY=${MAX_CONCURRENCY:-120}
PREFIX_PCT=${PREFIX_PCT:-90}
SEED=${SEED:-120}
PREFIX_LEN=$((PROMPT_TOKENS * PREFIX_PCT / 100))
SUFFIX_LEN=$((PROMPT_TOKENS - PREFIX_LEN))
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$ROOT/results/bench-${PROMPT_TOKENS}-${PREFIX_PCT}-c${MAX_CONCURRENCY}-n${NUM_PROMPTS}-$STAMP"
mkdir -p "$OUT"

control=$(control_row)
host=$(awk '{print $1}' <<<"$control")

ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$host" \
    docker exec -i "$BENCH_CONTAINER" bash -s -- \
    "$OUT" "$ROUTER_PORT" "$SERVED_MODEL_NAME" "$MODEL_PATH" \
    "$PREFIX_LEN" "$SUFFIX_LEN" "$COMPLETION_TOKENS" "$NUM_PROMPTS" \
    "$MAX_CONCURRENCY" "$SEED" <<'REMOTE'
set -euo pipefail
out=$1
port=$2
model=$3
model_path=$4
prefix_len=$5
suffix_len=$6
output_len=$7
num_prompts=$8
max_concurrency=$9
seed=${10}
export VLLM_PLUGINS=
vllm bench serve \
  --backend openai-chat \
  --base-url "http://localhost:$port" \
  --endpoint /v1/chat/completions \
  --model "$model" \
  --served-model-name "$model" \
  --tokenizer "$model_path" \
  --trust-remote-code \
  --dataset-name prefix_repetition \
  --prefix-repetition-prefix-len "$prefix_len" \
  --prefix-repetition-suffix-len "$suffix_len" \
  --prefix-repetition-num-prefixes 1 \
  --prefix-repetition-output-len "$output_len" \
  --num-prompts "$num_prompts" \
  --max-concurrency "$max_concurrency" \
  --ignore-eos --temperature 0 --seed "$seed" \
  --percentile-metrics ttft,tpot,e2el \
  --metric-percentiles 50,90 \
  --save-result --save-detailed \
  --result-dir "$out" --result-filename result.json \
  2>&1 | tee "$out/bench.log"
REMOTE

printf '结果目录: %s\n' "$OUT"
