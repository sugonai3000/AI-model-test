#!/bin/bash
# 实时进度看板（用户自己 tail / 定时看这个）
# 用法：bash progress.sh <tag> [outdir]
set -u
TAG=${1:?usage: progress.sh <tag> [outdir]}
ROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
NTASKS=${DEEPSWE_NTASKS:-113}
OUT=${2:-runs/$TAG}

R=$(ls -d "$ROOT/$OUT"/results/*/ 2>/dev/null | tail -1)
[ -z "$R" ] && R=$(ls -d "$ROOT/runs"/*/results/*/ 2>/dev/null | tail -1)

echo "==== $(date '+%F %T')  run=$TAG"
if [ -z "$R" ]; then
  echo "结果目录尚未生成，可能还在起容器 / 拉镜像"
else
  done_n=0; good_n=0; bad_n=0
  for rw in $(find "$R/details/deep_swe" -name reward.json 2>/dev/null); do
    done_n=$((done_n+1))
    grep -q '"reward": 1' "$rw" && good_n=$((good_n+1))
    grep -q '"apply_failed": 1' "$rw" && bad_n=$((bad_n+1))
  done
  echo "已评分 $done_n / $NTASKS    满分 $good_n    apply_failed $bad_n"
fi

echo "运行中容器:"
docker ps --format '  {{.Names}}' 2>/dev/null | grep -- '-main-1$' | sed -E 's/__[a-z0-9]{7}-main-1//' | sort -u | head -8

echo "串题哨兵（最近 5 条）:"
tail -5 "$ROOT/logs/sentinel-$TAG.log" 2>/dev/null || echo "  <无>"

echo "磁盘: $(df -h /public 2>/dev/null | awk 'NR==2{print $4}') 可用"
