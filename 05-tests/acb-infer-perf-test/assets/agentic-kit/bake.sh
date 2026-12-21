#!/usr/bin/env bash
# 步骤2：用消费方解释器（venv）在 1030 上生成 datasets 预处理缓存，随后离线校验
LOG=/public/home/USER/1030/logs/bake_cache.log
V=/public/home/USER/1030/agentic-env/bin
DEST=/public/home/USER/1030/agentic-hf-cache
REPO=semianalysisai/cc-traces-weka-062126-256k
BAKE=/public/home/USER/xyzbench-master/aiclusterbench/benchmarks/end_to_end/common/datasets/hf_cache.py

export HF_HUB_OFFLINE=1
export HF_DATASETS_OFFLINE=1

echo "[bake] start $(date +%H:%M:%S)" > "$LOG"
$V/python "$BAKE" bake --hf-home "$DEST" --repo "$REPO" --expect-rows 393 >> "$LOG" 2>&1
echo "[bake] bake rc=$?" >> "$LOG"
$V/python "$BAKE" verify --hf-home "$DEST" --repo "$REPO" --expect-rows 393 >> "$LOG" 2>&1
echo "[bake] verify rc=$?" >> "$LOG"
du -sh "$DEST" "$DEST/datasets"/* >> "$LOG" 2>&1
echo "[bake] FINISHED $(date +%H:%M:%S)" >> "$LOG"
