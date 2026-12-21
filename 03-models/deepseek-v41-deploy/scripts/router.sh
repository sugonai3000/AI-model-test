#!/bin/bash
# DeepSeek-V4.1 · sglang router（P/D 分离的统一入口）
#   在 P 段 master 节点（或任一能访问 P/D 的机器）上执行
#   bash router.sh [--dry-run]
#
# 作用：对外只暴露 ROUTER_PORT，内部把 prefill 请求发给 P、decode 发给 D
#
# 不同 sglang 版本 router 的启动方式不一样，用 ROUTER_BIN 覆盖：
#   0.5.x            python3 -m sglang_router.launch_server
#   带 router 二进制    sglang_router
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
cd "$DIR"
# shellcheck disable=SC1091
. "$DIR/config.env"

DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1

P_IP=$(awk '$1=="P"{print $3; exit}' "$DIR/node.conf")
D_IP=$(awk '$1=="D"{print $3; exit}' "$DIR/node.conf")
if [ -z "$P_IP" ] || [ -z "$D_IP" ]; then
  echo "[FATAL] node.conf 里 P 或 D 段为空"; exit 2
fi

ROUTER_BIN=${ROUTER_BIN:-python3 -m sglang_router.launch_server}
LOG="$LOG_DIR/router_$(date +%Y%m%d_%H%M%S).log"
mkdir -p "$LOG_DIR"

ARGS=(
  --pd-disaggregation
  --prefill "http://$P_IP:$API_PORT"
  --decode  "http://$D_IP:$API_PORT"
  --host 0.0.0.0
  --port "$ROUTER_PORT"
)

echo "router: P=$P_IP:$API_PORT  D=$D_IP:$API_PORT  对外=:$ROUTER_PORT"
echo "cmd: $ROUTER_BIN ${ARGS[*]}"

if [ "$DRY" = 1 ]; then exit 0; fi
if pgrep -f "sglang_router" >/dev/null 2>&1; then
  echo "[SKIP] 已有 router 在跑，先 bash start.sh stop"
  exit 0
fi
setsid $ROUTER_BIN "${ARGS[@]}" </dev/null >"$LOG" 2>&1 &
echo "router 已提交，日志 $LOG"
echo "验证：curl -s http://$P_IP:$ROUTER_PORT/v1/models"
