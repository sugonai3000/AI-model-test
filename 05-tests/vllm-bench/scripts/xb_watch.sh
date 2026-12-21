#!/usr/bin/env bash
# =============================================================================
# 推理服务压测 · 看进度小工具（只读，不干扰压测）
#
#   bash xb_watch.sh            快照：有没有在跑 / 跑的什么参数 / 最近记录
#   bash xb_watch.sh -f         跟随最新一次压测的实时输出（等价 tail -f 最新日志）
#   bash xb_watch.sh -w [秒]    面板模式，每 N 秒自动刷新（默认 5 秒，Ctrl-C 退出）
#
# 环境变量: OUT_ROOT（默认脚本同目录的 xb_results）、CONTAINER（默认 aisbench-eval）
# =============================================================================
set -uo pipefail

OUT_ROOT="${OUT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/xb_results}"
CONTAINER="${CONTAINER:-aisbench-eval}"

newest_log() { ls -t "$OUT_ROOT"/*.log 2>/dev/null | head -1; }

show_procs() {
  local p line conc nprom etime n
  p="$(docker exec "$CONTAINER" sh -c "ps -eo pid,etime,cmd 2>/dev/null | grep 'vllm bench serve' | grep -v grep" 2>/dev/null)"
  if [[ -z "$p" ]]; then
    echo "  压测进程 : 无（空闲）"
    return
  fi
  n="$(printf '%s\n' "$p" | grep -c .)"
  echo "  压测进程 : $n 个"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    conc="$(printf '%s' "$line" | sed -nE 's/.*--max-concurrency ([0-9]+).*/\1/p')"
    nprom="$(printf '%s' "$line" | sed -nE 's/.*--num-prompts ([0-9]+).*/\1/p')"
    etime="$(printf '%s' "$line" | awk '{print $2}')"
    echo "             并发=${conc:-?}  请求数=${nprom:-?}  已运行=${etime:-?}"
  done <<< "$p"
}

show_points() {
  local f="$OUT_ROOT/points.tsv"
  if [[ ! -s "$f" ]]; then echo "  最近记录 : （还没有）"; return; fi
  echo "  最近记录 :（时间 档位 并发 阶段 判定）"
  awk -F'\t' 'NR>1{printf "             %s  %-4s c%-4s %-7s %s\n", $1,$2,$3,$4,($24==""?"—":$24)}' "$f" | tail -6
}

snapshot() {
  echo "=============== 压测进度 $(date '+%m-%d %H:%M:%S') ==============="
  show_procs
  echo "  最新日志 : $(newest_log)"
  show_points
  [[ -s "$OUT_ROOT/report.md"        ]] && echo "  档级汇总 : $OUT_ROOT/report.md"
  [[ -s "$OUT_ROOT/auto_progress.log" ]] && echo "  挂机流水 : $OUT_ROOT/auto_progress.log"
  echo "=============================================================="
}

case "${1:-}" in
  -f)
    L="$(newest_log)"
    if [[ -n "$L" ]]; then exec tail -f "$L"; else echo "没找到日志（$OUT_ROOT/*.log）" >&2; exit 1; fi ;;
  -w)
    N="${2:-5}"
    while :; do clear; snapshot; echo "（每 ${N}s 刷新，Ctrl-C 退出）"; sleep "$N"; done ;;
  *)
    snapshot ;;
esac
