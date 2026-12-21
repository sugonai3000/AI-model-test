#!/usr/bin/env bash
# Step5 混部 · 新集群就绪工具（只做"起服务之前"的准备工作，拉起仍用 start.sh）
#
#   bash bootstrap.sh probe                 逐台体检：ssh/网卡/容器/卡数/vllm/权重/磁盘
#   IMAGE=<镜像> bash bootstrap.sh init     4 台建容器（幂等，已存在则跳过）
#   bash bootstrap.sh dropin <远端目录>      把本目录同步到 4 台（脚本落盘）
#   bash bootstrap.sh fallback              打印原版兜底路径
#
#   DRY=1 预演 init / dropin，不实际执行
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$DIR/config.env"

ACT=${1:-help}
ARG=${2:-}
DRY=${DRY:-0}
IP_PREFIX=${IP_PREFIX:-172.20}
SHM_SIZE=${SHM_SIZE:-32g}
IMAGE=${IMAGE:-}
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

tag() {  # 状态着色（不依赖 tput，输出到文件也安全）
  case "$1" in
    OK|YES|可建) printf '%-8s' "$1" ;;
    *)           printf '%-8s' "$1" ;;
  esac
}

# ---------------- probe ----------------
probe() {
  echo "自身 IP: ${SELF_IP:-未知（不在 ${IP_PREFIX}.x 网段？）}"
  echo "IFACE=${IFACE}   CONTAINER=${CONTAINER}   MODEL_DIR=${MODEL_DIR}"
  echo "体检中：vllm 版本每台要 15~25 秒（要 import 整个框架），全表 1~2 分钟，别掐断"
  echo
  printf '%-4s %-14s %-6s %-34s %-9s %-13s %-6s %-9s %s\n' \
         rank ip ssh iface container status cards vllm model

  local rank=0 ip c st cards vv model ifs dfh
  local bad=()
  for ip in "${IPS[@]}"; do
    c=$(container_of "$rank")
    st=''; cards='-'; vv='-'; model='-'; dfh=''; ifs='-'

    # ssh 免密
    local sshst
    if [[ "$ip" == "$SELF_IP" ]]; then sshst=本地
    elif ssh $SSH_OPTS "$SSH_USER@$ip" true 2>/dev/null; then sshst=OK
    else sshst=FAIL; fi

    if [[ "$sshst" == FAIL ]]; then
      bad+=("rank$rank $ip ssh 免密不通  →  ssh-copy-id $SSH_USER@$ip")
    else
      # 网卡：去掉 @if 后缀、虚拟网卡，去重后只留真实物理网卡
      ifs=$(on_node "$ip" ip -o -4 addr show scope global 2>/dev/null \
            | awk '{print $2}' | sed 's/@.*//' \
            | grep -vE '^(kube-|nodelocaldns|tunl0|docker|br-|veth|cali|flannel)' \
            | sort -u | paste -sd, - || true)
      [[ -z "$ifs" ]] && ifs='-'
      [[ ${#ifs} -gt 34 ]] && ifs="${ifs:0:31}..."

      st=$(on_node "$ip" docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null | tr -d '\r' || true)
      if [[ -z "$st" ]]; then
        bad+=("rank$rank $ip 无容器 $c  →  IMAGE=<镜像> bash bootstrap.sh init")
      elif [[ "$st" != running ]]; then
        model="容器$st"
        bad+=("rank$rank $ip 容器 $c 是 $st  →  docker start $c（起不来就 docker rm 后 init 重建）")
      else
        # 卡数：优先数 /dev/dri 的 renderD 节点（这个 hy-smi 版本不支持 -L）
        cards=$(on_node "$ip" docker exec "$c" bash -c 'n=$(ls /dev/dri 2>/dev/null | grep -c "^renderD"); if [ "${n:-0}" -gt 0 ]; then echo "$n"; else hy-smi 2>/dev/null | grep -cE "^[0-9]+[[:space:]]"; fi' 2>/dev/null | tr -d '\r' || true)
        # vllm --version 要 import 整个框架，单台 15~25 秒；外面套 timeout 防挂死
        vv=$(on_node "$ip" timeout 30 docker exec "$c" bash -c 'vllm --version 2>/dev/null | tail -1' 2>/dev/null | tr -d '\r' || true)
        [[ -z "$vv" ]] && vv='无'
        if on_node "$ip" docker exec "$c" test -r "$MODEL_DIR/config.json" 2>/dev/null; then model=权重OK
        else model=权重缺失; bad+=("rank$rank $ip 权重不可读 $MODEL_DIR  →  docker exec $c ls $MODEL_DIR"); fi
        dfh=$(on_node "$ip" docker exec "$c" df -h "$MODEL_DIR" 2>/dev/null | tail -1 | awk '{print $4}' || true)
        [[ -n "${cards:-}" && "$cards" != 4 ]] && bad+=("rank$rank $ip 卡数=${cards:-?}（应为 4）  →  容器内 ls /dev/dri 看 renderD，或查驱动 insmod")
        [[ "$vv" == 无 ]] && bad+=("rank$rank $ip 容器内没有 vllm  →  换带框架的镜像，或容器内装 vllm")
        if [[ -n "${dfh:-}" && "$dfh" == "0" ]]; then
          bad+=("rank$rank $ip 磁盘可用 0  →  清 $MODEL_DIR 所在盘，或把权重换到有余量的盘")
        fi
      fi
    fi

    local disk=''
    if [[ -n "${dfh:-}" && "$dfh" != "0" ]]; then disk=" ($dfh free)"; fi
    printf '%-4s %-14s %-6s %-34s %-9s %-13s %-6s %-9s %s\n' \
      "$rank" "$ip" "$sshst" "$ifs" "$c" "${st:-NO_CONTAINER}" \
      "$cards" "$vv" "$model$disk"
    rank=$((rank+1))
  done

  echo
  if [[ ${#bad[@]} -eq 0 ]]; then
    echo "结论：4 台就绪。下一步  DRY=1 bash start.sh up  看命令，再 bash start.sh up"
  else
    echo "结论：还有 ${#bad[@]} 项待解决"
    printf '  - %s\n' "${bad[@]}"
    echo
    echo "补齐后重跑  bash bootstrap.sh probe  全部 OK 再起服务"
  fi

  echo
  echo "提示："
  echo "  · 网卡候选里挑容器实际用于集群通信的那个（常见 eno2 / enp*），填进 config.env 的 IFACE；"
  echo "    填 auto 则 serve.sh 启动时按默认路由自动探测，探测到的会打进日志。"
  echo "  · 卡数不是 4：先确认 DCU 驱动已加载（insmod /usr/local/hyhal/dkms/*.ko，节点重启后不会自动恢复）。"
}

# ---------------- init ----------------
init() {
  if [[ -z "$IMAGE" ]]; then
    cat <<'EOF'
需要镜像：IMAGE=<镜像名> bash bootstrap.sh init

容器参数（已按 Step5 混部要求固化）：
  --network host --ipc host --privileged --shm-size <SHM_SIZE> --security-opt label=disable
  -v /data:/data  -v /public:/public  -v /usr/local/hyhal:/opt/hyhal:ro
  --device /dev/kfd --device /dev/dri [--device /dev/mkfd 存在才加]
  <IMAGE> sleep infinity

--network host 不能省：4 机 DP 握手走 RPC 19292，非 host 网络直接不通。
EOF
    exit 2
  fi

  local rank=0 ip c st
  for ip in "${IPS[@]}"; do
    c=$(container_of "$rank")
    st=$(on_node "$ip" docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null | tr -d '\r' || true)
    if [[ -n "$st" ]]; then
      echo "rank$rank $ip 已存在容器 $c（$st），跳过"
      rank=$((rank+1)); continue
    fi

    local cmd=(docker run -d --name "$c" --network host --ipc host --privileged
               --shm-size "$SHM_SIZE" --security-opt label=disable)
    local m
    for m in "${MOUNTS[@]:-}"; do
      [[ -n "$m" ]] && cmd+=(-v "$m")
    done
    local d
    for d in /dev/kfd /dev/dri /dev/mkfd; do
      if on_node "$ip" test -e "$d" 2>/dev/null; then cmd+=(--device "$d")
      else echo "  注意：$ip 上没有 $d，跳过该设备"; fi
    done
    cmd+=("$IMAGE" sleep infinity)

    if [[ "$DRY" == 1 ]]; then
      printf 'rank%s %s  ' "$rank" "$ip"; printf '%q ' "${cmd[@]}"; echo
    else
      on_node "$ip" "${cmd[@]}" >/dev/null
      echo "rank$rank $ip 已建容器 $c"
    fi
    rank=$((rank+1))
  done

  echo
  echo "下一步：确认容器内能跑 vllm、能读到 $MODEL_DIR，然后"
  echo "  bash bootstrap.sh probe"
}

# ---------------- dropin ----------------
dropin() {
  local remote=$1
  if [[ -z "$remote" ]]; then
    echo "用法：bash bootstrap.sh dropin <远端目录>   例：/public/home/<你>/model_serve/step5"
    exit 2
  fi
  local rank=0 ip
  for ip in "${IPS[@]}"; do
    if [[ "$DRY" == 1 ]]; then
      echo "rank$rank $ip → $remote（预演）"
    elif [[ "$ip" == "$SELF_IP" ]]; then
      mkdir -p "$remote"
      cp -a "$DIR/." "$remote/"
      echo "rank$rank $ip → $remote（本地直拷）"
    else
      tar czf - -C "$DIR" . \
        | ssh $SSH_OPTS "$SSH_USER@$ip" "mkdir -p '$remote' && tar xzf - -C '$remote'"
      echo "rank$rank $ip → $remote"
    fi
    rank=$((rank+1))
  done
  echo
  echo "落盘完成，之后在任一台（建议 head）执行："
  echo "  cd $remote && bash start.sh check"
}

# ---------------- fallback ----------------
fallback() {
  cat <<'EOF'
本 skill 的 Step5 脚本在集群上尚未完整跑通（4 次实跑均卡 DP 握手）。
现场优先用验证过的原版路径兜底：

  bash /public/home/__ACCOUNT__/start_mix_pc_realmtp_256k_20261114.sh

本版脚本的正确用法是「对照」而不是「直接起」：
  1) 先在 head 上跑原版，确认 4 台握手进得去（日志出现 Waiting for N remote core engine 后转正常）
  2) 本版 DRY=1 bash start.sh up，把打印出的命令与原版脚本逐项比对
  3) 差异只在参数时，再切本版真起；若握手仍超时，按 SKILL.md 第九节的方案 A 复用 runbook 的 step5_prepare

已知现象：Did not receive response from front-end process within 5 minutes → Engine core initialization failed
EOF
}

case "$ACT" in
  probe)    probe ;;
  init)     init ;;
  dropin)   dropin "$ARG" ;;
  fallback) fallback ;;
  help|*)   sed -n '2,9p' "$0"; exit 2 ;;
esac
