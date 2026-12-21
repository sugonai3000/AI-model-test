#!/bin/bash
# 复测串行执行器
# 逐档执行 acb，每档独立 config / output_dir / seed。
#
# 用法：
#   WORK_ROOT=/path/to/work bash run_retest.sh [manifest] [logfile]
#   不给 manifest 时读 $WORK_ROOT/configs_retest/manifest.tsv
#
# WORK_ROOT 默认为当前目录；acb 路径可用 ACB 环境变量覆盖。
set -uo pipefail

BASE=${WORK_ROOT:-$(pwd)}
ACB=${ACB:-acb}
MF=${1:-$BASE/configs_retest/manifest.tsv}
LOG=${2:-$BASE/logs/retest_$(date +%m%d_%H%M).log}

mkdir -p "$BASE/logs" "$BASE/outputs/retest2"
cd "$BASE" || exit 1

if [ ! -f "$MF" ]; then
  echo "[FAIL] manifest 不存在: $MF" | tee -a "$LOG"
  exit 1
fi

echo "===== RETEST START $(date '+%F %T') pid=$$ =====" | tee -a "$LOG"
echo "      manifest=$MF" | tee -a "$LOG"
echo "      总档位=$(grep -c . "$MF")" | tee -a "$LOG"

N=0
FAIL=0
while IFS=$'\t' read -r tag outdir cfg; do
  [ -z "$tag" ] && continue
  # 相对 output_dir 转绝对，避免 cwd 变化导致产物落到别处
  case "$outdir" in
    /*) : ;;
    *)  outdir="$BASE/${outdir#./}" ;;
  esac
  mkdir -p "$outdir"

  N=$((N+1))
  echo "" | tee -a "$LOG"
  echo "---------- [$N] $tag START $(date +%H:%M:%S) ----------" | tee -a "$LOG"
  echo "  cfg=$cfg" | tee -a "$LOG"
  echo "  out=$outdir" | tee -a "$LOG"

  "$ACB" exec -b inference_perf -c "$cfg" -o "$outdir" --run-id "$tag" >> "$LOG" 2>&1
  rc=$?

  if [ $rc -eq 0 ]; then
    echo "---------- [$N] $tag DONE rc=0 $(date +%H:%M:%S) ----------" | tee -a "$LOG"
  else
    FAIL=$((FAIL+1))
    echo "---------- [$N] $tag FAILED rc=$rc $(date +%H:%M:%S) ----------" | tee -a "$LOG"
  fi
done < "$MF"

echo "" | tee -a "$LOG"
echo "===== RETEST END $(date '+%F %T') 完成=$N 失败=$FAIL =====" | tee -a "$LOG"
