#!/usr/bin/env bash
# DeepSeek-V4.1-Flash-1017 · 1P1D 编排
#
#   bash start.sh check          前置自检（节点/模型/卡/IB/端口）
#   bash start.sh p              只起 prefill 段
#   bash start.sh d              只起 decode 段
#   bash start.sh pd             起 P+D（先 P 后 D，间隔 P_DELAY 秒）
#   bash start.sh router         起 router（对外统一入口）
#   bash start.sh all            pd + router
#   bash start.sh status         看进程与端口
#   bash start.sh stop           停全部（含 router）
#
# 环境变量：
#   NO_RADIX=1   关闭前缀缓存（默认开）
#   DRY=1        只打印将执行的命令，不真起
#   P_DELAY=30   pd 模式下起完 P 等多久再起 D
#
# 前提：config.env 与 node.conf 已按现场填好；本脚本可在任一能登录节点的机器上执行。
set -uo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$DIR"
# shellcheck disable=SC1091
. "$DIR/config.env"

ACTION=${1:-help}
NO_RADIX=${NO_RADIX:-0}
DRY=${DRY:-0}
P_DELAY=${P_DELAY:-30}

# ── 节点访问抽象 ────────────────────────────────────────────────
pod_by_ip() {
  "$KUBECTL" -n "$NS" get pods -o custom-columns='N:.metadata.name,I:.status.podIP' --no-headers 2>/dev/null \
    | awk -v ip="$1" '$2==ip && $1 !~ /router/ {print $1; exit}'
}

container_of() {  # 优先取 node.conf 第 4 列，否则用 config.env 的 CONTAINER
  local ip=$1
  local c
  c=$(awk -v ip="$ip" '$3==ip && NF>=4 {print $4; exit}' "$DIR/node.conf")
  echo "${c:-$CONTAINER}"
}

node_exec() {  # node_exec <ip> <cmd-string>
  local ip=$1 cmd=$2
  case "${LAUNCHER:-k8s}" in
    k8s)
      local pod
      pod=$(pod_by_ip "$ip")
      if [[ -z "$pod" ]]; then echo "[ERR] $ip 找不到 pod" >&2; return 1; fi
      "$KUBECTL" -n "$NS" exec "$pod" -- bash -c "$cmd"
      ;;
    ssh)
      local ct
      ct=$(container_of "$ip")
      ssh $SSH_OPTS "$SSH_USER@$ip" "docker exec $ct bash -c $(printf '%q' "$cmd")" 2>/dev/null
      ;;
    host)   # 服务直接跑在宿主机上，无容器
      ssh $SSH_OPTS "$SSH_USER@$ip" "bash -c $(printf '%q' "$cmd")" 2>/dev/null
      ;;
    *) echo "[ERR] LAUNCHER=${LAUNCHER} 不支持（k8s/ssh/host）" >&2; return 1 ;;
  esac
}

ips_of() { awk -v r="$1" '$1==r{print $3}' "$DIR/node.conf"; }

# ── 起一个角色 ──────────────────────────────────────────────────
launch() {  # launch <p|d> <ip>
  local role=$1 ip=$2 script
  [[ "$role" == p ]] && script=serve_p.sh || script=serve_d.sh

  local cmd="cd $DIR && NO_RADIX=$NO_RADIX"
  if [[ "$DRY" == 1 ]]; then
    echo "[DRY] $role @ $ip:"
    node_exec "$ip" "$cmd bash $script --dry-run" | tail -4
    return 0
  fi
  node_exec "$ip" "$cmd setsid bash $script </dev/null >>$LOG_DIR/${role}_$ip.boot.log 2>&1 &" \
    && echo "  $role 已提交 @ $ip"
}

# ── 子命令 ──────────────────────────────────────────────────────
case "$ACTION" in
  check)
    echo "LAUNCHER=${LAUNCHER}  MODEL=${MODEL_PATH}"
    echo "----------------------------------------------"
    while read -r role inst ip ct; do
      [[ "$role" == \#* || -z "${role:-}" ]] && continue
      printf '%-2s %-14s ' "$role" "$ip"
      if [[ "${LAUNCHER}" == k8s ]]; then
        pod=$(pod_by_ip "$ip")
        [[ -z "$pod" ]] && { echo "NO_POD"; continue; }
        printf '%-38s ' "$pod"
      else
        printf '%-38s ' "$(container_of "$ip")"
      fi
      out=$(node_exec "$ip" '
        m=$([ -r "$MODEL_PATH/config.json" ] && echo model_OK || echo model_MISSING)
        n=$( (hy-smi -L 2>/dev/null || rocm-smi -i 2>/dev/null) | grep -c . )
        ib=$(ibv_devinfo -l 2>/dev/null | grep -c "Infiniband device")
        printf "%s cards=%s ib=%s" "$m" "$n" "$ib"' 2>/dev/null | tr -d '\r')
      echo "${out:-EXEC_FAIL}"
    done < "$DIR/node.conf"
    echo "----------------------------------------------"
    echo "依赖文件："
    printf '  deepepe config  %s %s\n' "$DEEPEP_CONFIG" \
      "$([ -r "$DEEPEP_CONFIG" ] && echo OK || echo '【缺失，需放到同目录】')"
    printf '  node.conf       %s 行\n' "$(grep -vc '^#' "$DIR/node.conf" 2>/dev/null || echo 0)"
    ;;

  p)    for ip in $(ips_of P); do launch p "$ip"; done ;;
  d)    for ip in $(ips_of D); do launch d "$ip"; done ;;
  pd)
    for ip in $(ips_of P); do launch p "$ip"; done
    echo "  等 ${P_DELAY}s 再起 D（让 P 先占住 bootstrap）"
    [[ "$DRY" != 1 ]] && sleep "$P_DELAY"
    for ip in $(ips_of D); do launch d "$ip"; done
    echo "P+D 已提交，用 start.sh status 跟"
    ;;
  router)
    if [[ "$DRY" == 1 ]]; then bash "$DIR/router.sh" --dry-run; else bash "$DIR/router.sh"; fi
    ;;
  all)
    "$0" pd
    echo "  router 一并起（P/D 未就绪时 router 会自动重试，不必等）"
    if [[ "$DRY" == 1 ]]; then bash "$DIR/router.sh" --dry-run; else bash "$DIR/router.sh"; fi
    ;;
  status)
    while read -r role inst ip ct; do
      [[ "$role" == \#* || -z "${role:-}" ]] && continue
      n=$(node_exec "$ip" "pgrep -cf 'sglang' 2>/dev/null || echo 0" 2>/dev/null | tr -d '\r')
      printf '%-2s %-14s procs=%s\n' "$role" "$ip" "${n:-?}"
    done < "$DIR/node.conf"
    ph=$(ips_of P | head -1); dh=$(ips_of D | head -1)
    printf 'P 口  http://%s:%s/v1/models  -> %s\n' "$ph" "$API_PORT" \
      "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$ph:$API_PORT/v1/models" 2>/dev/null)"
    printf 'D 口  http://%s:%s/v1/models  -> %s\n' "$dh" "$API_PORT" \
      "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$dh:$API_PORT/v1/models" 2>/dev/null)"
    printf 'Router http://%s:%s/v1/models -> %s\n' "$ph" "${ROUTER_PORT:-30001}" \
      "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$ph:${ROUTER_PORT:-30001}/v1/models" 2>/dev/null)"
    ;;
  stop)
    while read -r role inst ip ct; do
      [[ "$role" == \#* || -z "${role:-}" ]] && continue
      node_exec "$ip" "pkill -9 -f sglang || true" >/dev/null 2>&1 && echo "  stopped $ip"
    done < "$DIR/node.conf"
    node_exec "$(ips_of P | head -1)" "pkill -9 -f sglang_router || true" >/dev/null 2>&1 && echo "  stopped router"
    ;;
  help|*) sed -n '2,18p' "$0"; exit 2 ;;
esac
