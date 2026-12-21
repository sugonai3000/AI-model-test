#!/bin/bash
# sglang PD router —— 三个坑都在这里修好了，别乱改
# 坑1 代理：reqwest 不认 NO_PROXY 里的 CIDR(172.20.0.0/16)，出站到 172.20.2.x:8000 会被
#          squid(172.20.0.172:3128) 代理，长 prefill 被 squid 读超时掐断 ->
#          "Prefill server failed ... error sending request for url"
# 坑2 tokenizer：不给 tokenizer 路径时 router 把本地目录 /model/... 当 HF repo id 去下载，
#          无外网 -> "Failed to load tokenizer ... huggingface.co/api/models//model/..."
#          （之后会 fallback 本地成功，但每次注册白等 2s，日志一直刷 ERROR）
# 坑3 端口：9922 在某些集群被别人的端口转发占用，用 19923
#
# 本文件由 setup.sh 按 node.conf 生成 --prefill/--decode，换拓扑请重跑 setup.sh，
# 不要手工改下面的后端列表（容易漏）。
cd "$(dirname "$0")" || exit 1
mkdir -p logs
set -o pipefail
export PYTHONUNBUFFERED=1

unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
# reqwest 不认 CIDR，只能逐个列；这里由 setup.sh 填成 node.conf 里的全部节点
export NO_PROXY=__NOPROXY__
export no_proxy="$NO_PROXY"
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 HF_DATASETS_OFFLINE=1

MODEL_PATH="${MODEL_PATH:-__MODEL__}"

# 重复启动会 panic: FailedToCreateHTTPListener(98)，先查端口
if netstat -tlnp 2>/dev/null | grep -q ':__PORT__ '; then
    echo "[ERROR] __PORT__ 已被占用，先杀旧 router："
    netstat -tlnp 2>/dev/null | grep ':__PORT__ '
    exit 1
fi

# 日志目录：优先沿用 up.sh 传进来的 LOGDIR / LOG_DIR，否则落本地 logs/
# 文件名带时间戳到秒，重启不覆盖
LOGDIR="${LOGDIR:-${LOG_DIR:-logs}}"
mkdir -p "$LOGDIR"
LOG="$LOGDIR/log_route_$(date +%m%d_%H%M%S).log"
echo "[$(date '+%F %T')] start router -> $LOG  (no-proxy / offline-tokenizer / model=$MODEL_PATH)"

__BACKENDS__
  --policy round_robin \
  --tokenizer-path "$MODEL_PATH" \
  --host 0.0.0.0 --port __PORT__ \
  --request-timeout-secs 1200 2>&1 | tee -a "$LOG"
