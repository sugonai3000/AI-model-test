#!/bin/bash
# 把补跑结果并入主轮交付目录，重生成汇总并打包
#
# 用法：bash merge_rest.sh <补跑 runs 目录> <交付目录> [标签]
#   bash merge_rest.sh runs/ds10_rest runs/DELIVER_ds113_20261107 final-113
#
# 做什么：
#   1. 逐题整目录替换（不是合并文件）—— 保证重跑的题用的是新产出，不留旧轨迹混着
#   2. 补跑日志收进交付目录 logs/，用 acb-<tag>.log / sentinel-<tag>.log / runner-<tag>.log 命名
#   3. 配置收进 config/
#   4. 重跑 archive_run.py 重生成 summary.csv / summary.json / MANIFEST.txt
#   5. 打 tar.gz + sha256
#
# 注意：执行前先把旧的 summary.* 备份到 _pre_merge_backup/，便于回溯合并前的数字。
set -u
ROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
SRC=$ROOT/${1:?usage: merge_rest.sh <rest_runs_dir> <deliver_dir> [label]}
D=$ROOT/${2:?usage: merge_rest.sh <rest_runs_dir> <deliver_dir> [label]}
LABEL=${3:-final}

TS=$(ls -d "$SRC"/results/*/ 2>/dev/null | tail -1)
TS13=$(ls -d "$D"/results/*/ 2>/dev/null | tail -1)
if [ -z "$TS" ] || [ -z "$TS13" ]; then echo "缺少结果目录 rest=$TS deliver=$TS13"; exit 1; fi
echo "补跑结果: $TS"
echo "交付目录: $TS13"

echo "=== 0) 备份合并前汇总 ==="
mkdir -p "$D/_pre_merge_backup"
cp -f "$D"/summary.csv "$D"/summary.json "$D"/MANIFEST.txt "$D/_pre_merge_backup/" 2>/dev/null

echo "=== 1) 逐题并入（整题目录替换）==="
n=0
for t in $(ls "$TS/details/deep_swe"); do
  rm -rf "$TS13/details/deep_swe/$t"
  cp -r "$TS/details/deep_swe/$t" "$TS13/details/deep_swe/"
  n=$((n+1))
  echo "  + $t"
done
echo "并入 $n 题，现有题目目录数=$(ls "$TS13/details/deep_swe" | wc -l)"

echo "=== 2) 补跑日志收进同一目录 ==="
mkdir -p "$D/logs"
for f in "$ROOT"/logs/deepswe-*.log "$ROOT"/logs/sentinel-*.log "$ROOT"/logs/*-runner.log; do
  [ -f "$f" ] || continue
  b=$(basename "$f")
  case "$b" in
    deepswe-*) cp -f "$f" "$D/logs/acb-${b#deepswe-}" ;;
    sentinel-*) cp -f "$f" "$D/logs/$b" ;;
    *)          cp -f "$f" "$D/logs/runner-${b%-runner.log}.log" ;;
  esac
done

echo "=== 3) 保存配置 ==="
mkdir -p "$D/config"
cp -f "$ROOT"/configs/*.yaml "$D/config/" 2>/dev/null

echo "=== 4) 重新生成汇总 ==="
python3 "$ROOT/scripts/archive_run.py" "$D" "$LABEL"

echo "=== 5) 打包存档 ==="
cd "$ROOT/runs" || exit 1
B=$(basename "$D")
tar czf "$B.tar.gz" "$B" 2>/dev/null
sha256sum "$B.tar.gz" > "$B.tar.gz.sha256" 2>/dev/null
ls -lh "$B.tar.gz" 2>/dev/null | awk '{print "  包大小: "$5}'
cat "$B.tar.gz.sha256" 2>/dev/null
echo "=== 完成 ==="
