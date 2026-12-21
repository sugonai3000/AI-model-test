#!/bin/bash
# 一次跑完不串题的唯一入口：门禁 → 哨兵 → ACB 全量 → 停哨兵 → 自检
#
# 用法：bash run_onepass.sh <config.yaml> <tag> [outdir]
#   config.yaml  相对 $ROOT/configs/，如 ds113-c2.yaml
#   tag          本轮标识，决定日志名 logs/deepswe-<tag>.log、哨兵 logs/sentinel-<tag>.log
#   outdir       结果目录，默认 runs/<tag>；必须与 config 里的 output_dir 一致，
#                否则最后的自检会扫不到结果（这是踩过的坑）
#
# 强烈建议在 tmux 里跑：
#   tmux new -s onepass -d "bash run_onepass.sh ds113-c2.yaml ds113c2 runs/ds113_c2"
set -u
ROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
CFG=${1:?usage: run_onepass.sh <config.yaml> <tag> [outdir]}
TAG=${2:?usage: run_onepass.sh <config.yaml> <tag> [outdir]}
OUT=${3:-runs/$TAG}
cd "$ROOT" || exit 1
mkdir -p logs runs

echo "== [1/4] 前置检查 =="
bash preflight.sh || { echo "前置检查未通过，终止。"; exit 1; }

echo "== [2/4] 启动串题哨兵 =="
tmux kill-session -t "sen-$TAG" 2>/dev/null
tmux new-session -d -s "sen-$TAG" "bash $ROOT/sentinel.sh $TAG 1"
sleep 3

echo "== [3/4] 下发单次全量 ACB =="
bash launch_acb.sh "$CFG" "$TAG"
RC=$?

echo "== [4/4] 停止哨兵并自检 =="
tmux kill-session -t "sen-$TAG" 2>/dev/null
echo "ACB rc=$RC"
R=$(ls -d "$ROOT/$OUT"/results/*/ 2>/dev/null | tail -1)
echo "结果目录: ${R:-<未生成>}"
[ -n "$R" ] && python3 "$ROOT/scripts/verify_run.py" "$R"
echo "日志: $ROOT/logs/deepswe-$TAG.log"
echo "哨兵: $ROOT/logs/sentinel-$TAG.log"
exit $RC
