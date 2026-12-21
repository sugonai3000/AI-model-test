#!/usr/bin/env bash
# Step5 混部（decode 优先）· 单实例 4 节点 × 4 卡 = tp4 / dp4 / ep16
# 本脚本在任一能登录其余节点的机器上执行（head 本地直接跑，其余走 ssh）
#
#   bash start.sh check                前置自检（容器/权重/卡数）
#   bash start.sh up                   拉起 4 节点（默认 MODE=perf PC=0）
#   MODE=perf PC=1 bash start.sh up    开前缀缓存
#   MODE=acc  bash start.sh up         精度口径（标准拒绝采样）
#   DRY=1 bash start.sh up             只打印命令
#   bash start.sh status | stop        前置体检用 bootstrap.sh probe
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$DIR/config.env"

ACTION=${1:-help}
PC=${PC:-0}
MODE=${MODE:-perf}
DRY=${DRY:-0}
IP_PREFIX=${IP_PREFIX:-172.20}

SELF_IP=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E "^${IP_PREFIX}\." | head -1 || true)

container_of() {  # $1=rank
  local r=$1
  if [[ -n "${CONTAINERS[$r]:-}" ]]; then
    echo "${CONTAINERS[$r]}"
  else
    echo "$CONTAINER"
  fi
}

on_node() {  # on_node <ip> <cmd...>
  local ip=$1; shift
  if [[ "$ip" == "$SELF_IP" ]]; then
    "$@"
  else
    ssh $SSH_OPTS "$SSH_USER@$ip" "$(printf '%q ' "$@")"
  fi
}

procs_on() {  # procs_on <ip> <container>
  local p
  p=$(on_node "$1" docker exec "$2" pgrep -cf 'vllm serve' 2>/dev/null | head -1 || true)
  echo "${p:-0}"
}

launch() {  # launch <rank> <ip>
  local rank=$1 ip=$2 c
  c=$(container_of "$rank")
  if [[ "$DRY" == 1 ]]; then
    on_node "$ip" docker exec -e "NODE_RANK=$rank" -e "PC=$PC" -e "MODE=$MODE" "$c" bash "$DIR/serve.sh" --dry-run
  else
    # 必须用 login shell + nohup：docker exec -d 起的进程 c10d 拿不到主机名，
    # dp 握手会卡到 5 分钟超时（实测）
    on_node "$ip" docker exec -e "HOSTNAME=$ip" "$c" bash -lc \
      "cd '$DIR' && NODE_RANK=$rank PC=$PC MODE=$MODE nohup bash serve.sh >/dev/null 2>&1 &"
  fi
}

case "$ACTION" in
  check)
    echo "SELF_IP=${SELF_IP:-未知}  MODE=$MODE  PC=$PC  IFACE=$IFACE  max_len=$MAX_MODEL_LEN"
    printf 'assets  ep_table=%s  expert_placement=%s\n' \
      "$([ -r "$EP_FUSED_MOE_TABLE" ] && echo OK || echo MISSING)" \
      "$([ -r "$EXPERT_PLACEMENT" ] && echo OK || echo MISSING)"
    printf '%-4s %-14s %-14s %-5s %-12s %-6s %-6s %-11s %s\n' \
           rank ip container ssh status procs cards vllm model
    rank=0
    for ip in "${IPS[@]}"; do
      c=$(container_of "$rank")
      if [[ "$ip" == "$SELF_IP" ]]; then sshst=local
      elif ssh $SSH_OPTS "$SSH_USER@$ip" true 2>/dev/null; then sshst=OK
      else sshst=FAIL; fi
      st=$(on_node "$ip" docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null | tr -d '\r' || true)
      if [[ -z "$st" ]]; then
        printf '%-4s %-14s %-14s %-5s %-12s\n' "$rank" "$ip" "$c" "$sshst" NO_CONTAINER
      elif [[ "$st" != running ]]; then
        printf '%-4s %-14s %-14s %-5s %-12s %s\n' "$rank" "$ip" "$c" "$sshst" "$st" "（先 docker start $c）"
      else
        cards=$(on_node "$ip" docker exec "$c" bash -c 'n=$(ls /dev/dri 2>/dev/null | grep -c "^renderD"); if [ "${n:-0}" -gt 0 ]; then echo "$n"; else hy-smi 2>/dev/null | grep -cE "^[0-9]+[[:space:]]"; fi' 2>/dev/null | tr -d '\r' || true)
        # vllm --version 要 import 整个框架，单台 15~25 秒；外面套 timeout 防挂死
        vv=$(on_node "$ip" timeout 30 docker exec "$c" bash -c 'vllm --version 2>/dev/null | tail -1' 2>/dev/null | tr -d '\r' || true)
        if on_node "$ip" docker exec "$c" test -r "$MODEL_DIR/config.json" 2>/dev/null; then m=OK; else m=MISSING; fi
        printf '%-4s %-14s %-14s %-5s %-12s %-6s %-6s %-11s %s\n' \
          "$rank" "$ip" "$c" "$sshst" "$st" "$(procs_on "$ip" "$c")" \
          "${cards:-?}" "${vv:-无}" "$m"
      fi
      rank=$((rank+1))
    done
    echo
    echo "逐项诊断（网卡候选 / 磁盘 / 待补项）：bash bootstrap.sh probe"
    ;;
  up)
    rank=0
    for ip in "${IPS[@]}"; do launch "$rank" "$ip"; rank=$((rank+1)); done
    echo "已提交 4 节点（MODE=$MODE PC=$PC TOOL=$TOOL max_len=$MAX_MODEL_LEN）"
    echo "本地盘加载约 15–20 分钟到 HTTP 200，用 start.sh status 跟。"
    ;;
  status)
    rank=0
    for ip in "${IPS[@]}"; do
      c=$(container_of "$rank")
      printf 'rank%d %-14s %-20s procs=%s\n' "$rank" "$ip" "$c" "$(procs_on "$ip" "$c")"
      rank=$((rank+1))
    done
    printf 'API http://%s:%s/v1/models -> %s\n' "${IPS[0]}" "$API_PORT" \
      "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://${IPS[0]}:$API_PORT/v1/models" 2>/dev/null)"
    ;;
  stop)
    rank=0
    for ip in "${IPS[@]}"; do
      c=$(container_of "$rank")
      on_node "$ip" docker exec "$c" bash "$DIR/stop.sh" || true
      echo "  stopped $ip ($c)"
      rank=$((rank+1))
    done
    ;;
  help|*)
    sed -n '2,10p' "$0"; exit 2
    ;;
esac
