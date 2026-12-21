#!/bin/bash
# ACB 下发器 —— 在宿主机上起 deepswe-runner 容器，容器内执行 `acb run --config`
#
# 三个必须保留的细节（少一个就跑不起来）：
#   1. --add-host local-vllm:<IP> + PIER_LOCAL_VLLM_HOST/PORT
#      容器内 config 写的是 http://local-vllm:9922/v1，靠这个把域名解析到推理服务
#   2. -v $ROOT/dockercfg:/root/.docker
#      把宿主机的 docker proxy 配置传进去。容器内 docker CLI 看不到它就不会给
#      docker build 注入 HTTP_PROXY，pier 建 egress-proxy 时 apt install squid 必失败
#   3. -e DOCKER_BUILDKIT=0 只能加在这里
#      不要 export 到宿主机全局环境/ ~/.bashrc —— 曾因此让 egress-proxy 构建报
#      "Unable to locate package squid"（旧 builder 拿不到代理）
#
# 用法：bash launch_acb.sh <config.yaml> <tag>
#   注意 config 文件名是相对 $ROOT/configs/ 的，如 ds113-c2.yaml
#
# 坑：这里用的是 docker run --rm 前台运行。若该脚本所在的 tmux/session 被外部杀掉，
#     容器会一起消失且拿不到退出码。正式跑请用 run_onepass.sh / run_rest.sh（带 EXIT trap）。
set -u
ROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
CFG=${1:?usage: launch_acb.sh <config.yaml> <tag>}
TAG=${2:?usage: launch_acb.sh <config.yaml> <tag>}
MODEL_HOST=${MODEL_HOST:-1.2.3.4}
MODEL_PORT=${MODEL_PORT:-9922}
PROXY=${EGRESS_PROXY:-http://1.2.3.4:3128}
RUNNER_IMAGE=${DEEPSWE_RUNNER_IMAGE:-deepswe-runner:0.1}

mkdir -p "$ROOT/logs"
LOG=$ROOT/logs/deepswe-$TAG.log

{
  echo "=================================================================="
  echo " DeepSWE run  tag=$TAG  config=$CFG"
  echo " start $(date '+%F %T')"
  echo " model  http://$MODEL_HOST:$MODEL_PORT/v1"
  echo " log    $LOG"
  echo " docker proxy config: $HOME/.docker/config.json -> /root/.docker/config.json"
  echo "=================================================================="
} >> "$LOG"

docker run --rm --name "deepswe-$TAG" \
  --add-host local-vllm:"$MODEL_HOST" \
  -e PIER_LOCAL_VLLM_HOST="$MODEL_HOST" \
  -e PIER_LOCAL_VLLM_PORT="$MODEL_PORT" \
  -e no_proxy=1.2.3.4/16,1.2.3.4,localhost,local-vllm \
  -e NO_PROXY=1.2.3.4/16,1.2.3.4,localhost,local-vllm \
  -e LITELLM_LOCAL_MODEL_COST_MAP=true \
  -e DOCKER_BUILDKIT=0 \
  -e HTTP_PROXY="$PROXY" \
  -e HTTPS_PROXY="$PROXY" \
  -v "$ROOT/dockercfg:/root/.docker" \
  -v /var/run/docker.sock:/var/run/docker.sock:ro \
  -v "$ROOT":"$ROOT" \
  -w "$ROOT" \
  "$RUNNER_IMAGE" \
  -c "acb run --config $ROOT/configs/$CFG" >> "$LOG" 2>&1
rc=$?

{
  echo "=================================================================="
  echo " end $(date '+%F %T')  rc=$rc"
  echo "=================================================================="
} >> "$LOG"
exit $rc
