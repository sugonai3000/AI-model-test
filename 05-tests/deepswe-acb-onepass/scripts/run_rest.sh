#!/bin/bash
# 补跑脚本 —— 只跑一批指定题目（中断后续跑 / 故障重跑）
#
# 与 run_onepass.sh 的区别就两点，但都是血泪：
#   1. EXIT trap 记录退出码
#      上一轮用 docker run --rm 前台跑，09:32 被外部中断后容器与 tmux 同时消失，
#      既没 rc 也没 Traceback，无法区分「正常结束」和「被外部杀掉」。
#      现在每次退出都会写一行 EXIT rc=...，后面紧跟 ACB rc=... 才是正常结束。
#   2. 顺手杀掉上一轮遗留的哨兵 session，避免两个哨兵同时写同一个日志
#
# 用法：bash run_rest.sh <config.yaml> <tag> [outdir]
#   准备：把要跑的题目子集放进 $ROOT/src/tasks_<x>/，config 里 deep_swe_path 指向它
#         （不要只改 sample_seed，subset 必须靠目录隔离）
set -u
ROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
CFG=${1:?usage: run_rest.sh <config.yaml> <tag> [outdir]}
TAG=${2:?usage: run_rest.sh <config.yaml> <tag> [outdir]}
OUT=${3:-runs/$TAG}
cd "$ROOT" || exit 1
mkdir -p logs runs

LOGF=$ROOT/logs/$TAG-runner.log
exec >> "$LOGF" 2>&1
echo "================ $(date '+%F %T') 补跑开始 (pid=$$) ================"
trap 'echo "[$(date "+%F %T")] EXIT rc=$? —— 若此处无紧随其后的 ACB rc，说明脚本被外部中断" >> $LOGF' EXIT

echo "== [1/4] 前置检查 =="
bash preflight.sh || { echo "前置检查未通过，终止。"; exit 1; }

echo "== [2/4] 启动哨兵 =="
tmux kill-session -t "sen-$TAG" 2>/dev/null
tmux new-session -d -s "sen-$TAG" "bash $ROOT/sentinel.sh $TAG 1"
sleep 3

echo "== [3/4] 下发补跑题集 =="
bash launch_acb.sh "$CFG" "$TAG"
RC=$?
echo "[$(date '+%F %T')] ACB rc=$RC"

echo "== [4/4] 收尾自检 =="
tmux kill-session -t "sen-$TAG" 2>/dev/null
R=$(ls -d "$ROOT/$OUT"/results/*/ 2>/dev/null | tail -1)
echo "结果目录: ${R:-<未生成>}"
[ -n "$R" ] && python3 "$ROOT/scripts/verify_run.py" "$R"
echo "================ $(date '+%F %T') 补跑结束 rc=$RC ================"
exit $RC
