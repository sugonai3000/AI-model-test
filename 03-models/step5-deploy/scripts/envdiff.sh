#!/usr/bin/env bash
# Step5 混部 · 环境变量对照工具
#
# 用途：本版脚本握手超时、但参数已经和原版对齐时，用它找出"到底少了哪些 env"。
# 原理：直接读运行中进程的 /proc/<pid>/environ，比读脚本可靠（脚本里的 export 不一定全生效）。
#
#   1) 用原版脚本把服务拉起来，在任一节点执行：
#        bash envdiff.sh dump step5 /tmp/orig.env
#   2) 停掉原版，用本版起（握手失败也行，进程会活 5 分钟）
#        bash envdiff.sh dump step5 /tmp/mine.env
#   3) 对比：
#        bash envdiff.sh diff /tmp/orig.env /tmp/mine.env
#
# 也可以先只 dump 原版，看清它到底带了多少变量（通常 120~200 条）。
set -euo pipefail

ACT=${1:-help}
case "$ACT" in
  dump)
    C=${2:?容器名}
    OUT=${3:-/tmp/env_$(date +%H%M%S).env}
    echo "从容器 $C 抓 vllm 主进程 env → $OUT"
    docker exec "$C" bash -c '
      pids=$(pgrep -f "vllm" 2>/dev/null | head -5)
      if [ -z "$pids" ]; then echo "NO_VLLM_PROC"; exit 0; fi
      for p in $pids; do
        echo "### pid=$p cmd=$(tr "\0" " " < /proc/$p/cmdline 2>/dev/null | cut -c1-100)"
        tr "\0" "\n" < /proc/$p/environ 2>/dev/null | grep -E "^[A-Za-z_][A-Za-z0-9_]*=" | sort
        echo
      done
    ' > "$OUT"
    if grep -q NO_VLLM_PROC "$OUT"; then
      echo "容器里没有 vllm 进程——服务没起，或进程名不匹配。先确认 ps -ef | grep vllm"
      exit 1
    fi
    echo "抓了 $(grep -cE '^[A-Za-z_][A-Za-z0-9_]*=' "$OUT") 条变量，$(grep -c '^### pid=' "$OUT") 个进程"
    ;;

  diff)
    A=${2:?原版 env}
    B=${3:?本版 env}
    [ -r "$A" ] || { echo "读不到 $A"; exit 1; }
    [ -r "$B" ] || { echo "读不到 $B"; exit 1; }
    keys() { grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$1" | cut -d= -f1 | sort -u; }
    echo "原版 $(keys "$A" | wc -l) 条 · 本版 $(keys "$B" | wc -l) 条"
    echo
    echo "=== 原版有、本版没有（重点补这些）==="
    comm -23 <(keys "$A") <(keys "$B") | sed 's/^/  /' | head -80
    echo
    echo "=== 本版有、原版没有（可能多设了）==="
    comm -13 <(keys "$A") <(keys "$B") | sed 's/^/  /' | head -40
    echo
    echo "=== 同名但值不同 ==="
    diff -u <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$A" | sort -u) \
            <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$B" | sort -u) \
      | grep -E '^[-+][A-Za-z_]' | head -60 || true
    ;;

  help|*)
    sed -n '2,20p' "$0"
    exit 2
    ;;
esac
