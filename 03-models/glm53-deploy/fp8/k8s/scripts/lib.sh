#!/bin/bash
# 公共函数库 —— 被 precheck.sh / launch_all.sh / verify.sh 等 source
#
# 运行位置：ai01 登录节点
# 拓扑不硬编码：全部从 config.env + node.conf 派生，换集群只改 config.env 与 node.conf。
# 所有远程调用内部自行 source /etc/profile（避免 PATH 被污染），
# 并对 kubectl exec 加外层 timeout（存储挂死时 exec 本身会卡住）。

LIBDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
[ -f "$LIBDIR/config.env" ] && . "$LIBDIR/config.env"

# 环境变量优先于 config.env
WS=${WS:-$HOME/glm53_ws}
MODEL=${MODEL:-glm5}
ROUTER=${ROUTER:-}
MODEL_PATH=${MODEL_PATH:-/models}
MODEL_HOST_PATH=${MODEL_HOST_PATH:-/public/ai_data/model}
UPLOAD_DEST=${UPLOAD_DEST:-$HOME/glm53_ws}
API_PORT=${API_PORT:-8000}

# ---- 运行时 ----
# k8s    : 平台已建好 Pod，本 skill 只 kubectl exec 进去（默认，原行为）
# docker : 各节点上用 docker 起常驻容器，本 skill 用 docker exec 进去
RUNTIME=${RUNTIME:-k8s}
DOCKER_CTN=${DOCKER_CTN:-glm5}
DOCKER_IMAGE=${DOCKER_IMAGE:-}
# 跳板机 → 节点 的方式。留空表示跳板机就是节点本机（单机/本机模式）
DOCKER_SSH=${DOCKER_SSH-ssh}
# ssh 选项：默认自动接受新 host key（否则首次连接会在脚本里卡住等输入）
DOCKER_SSH_OPTS=${DOCKER_SSH_OPTS--o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new}
# 容器要挂的宿主路径（空格分隔，自动 -v src:src）
DOCKER_MOUNTS=${DOCKER_MOUNTS:-/public/home /opt/dtk}
RTIMEOUT=${RTIMEOUT:-30}

# 拓扑文件：显式 CONF > 上传目录 > 工作区自带
if [ -z "$CONF" ]; then
  if [ -f "$UPLOAD_DEST/node.conf" ]; then
    CONF=$UPLOAD_DEST/node.conf
  else
    CONF=$WS/models/$MODEL/node.conf
  fi
fi

# 带超时的 kubectl 包装：_x <秒> <kubectl 参数...>
_x() {
  local t=$1; shift
  ( source /etc/profile 2>/dev/null; timeout "$t" kubectl "$@" 2>&1 )
}

kc() {
  source /etc/profile 2>/dev/null
  kubectl "$@"
}

# 按 IP 反查 pod 名。pod 名随 ReplicaSet 重建会变，IP 才是稳定标识。
pod_by_ip() {
  ( source /etc/profile 2>/dev/null
    kubectl get pods -o wide --no-headers 2>/dev/null \
      | awk -v ip="$1" '$6==ip{print $1; exit}' )
}

# ============================================================
#  运行时抽象层 —— 上层脚本一律用下面四个原语，不直接碰 kubectl / docker
# ============================================================
# 只有这一层知道目标是「Pod」还是「docker 容器」。上层拿 IP 说话。
# 加新运行时（如 podman）只需在四个函数里各加一个分支。

# 目标显示名：k8s 用 pod 名，docker 用 <容器名>@<IP>
# 找不到目标时返回 NO_TARGET（调用方据此跳过并报错）
r_name() {
  case "$RUNTIME" in
    k8s) local p; p=$(pod_by_ip "$1"); echo "${p:-NO_TARGET}" ;;
    *)   echo "${DOCKER_CTN}@$1" ;;
  esac
}

# 在目标内执行一段 bash 脚本，输出原样回传
# 脚本内容走 stdin（bash -s），彻底避开引号/美元符的多层转义
# 注意：脚本里要让【远端】展开的变量写成 \$(...) 或 '$x'
r_exec() {
  local ip=$1; shift
  local script="$*"
  case "$RUNTIME" in
    k8s)
      local pod; pod=$(pod_by_ip "$ip")
      if [ -z "$pod" ]; then echo "[NO_TARGET] $ip" >&2; return 127; fi
      _x "$RTIMEOUT" exec "$pod" -- bash -c "$script"
      ;;
    docker)
      if [ -n "$DOCKER_SSH" ]; then
        # 过滤 ssh 登录 banner：不少集群的 sshd 会先打一行
        #   "Authorized users only. All activities may be monitored and reported."
        # 它会插到 stdout 最前面，让所有"按行号取结果"的探针把 banner 当成数据
        # （POD5 实测：p5c9 的存储检查因此误报 STORAGE FAIL）。
        # 用 sed 而不是 grep -v：sed 无匹配时也返回 0，不会在 pipefail 下把调用判成失败。
        printf '%s' "$script" | timeout "$RTIMEOUT" $DOCKER_SSH $DOCKER_SSH_OPTS "$ip" \
          "docker exec -i $DOCKER_CTN bash -s" 2>&1 \
          | sed '/Authorized users only/d; /All activities may be monitored/d' 
      else
        printf '%s' "$script" | timeout "$RTIMEOUT" docker exec -i "$DOCKER_CTN" bash -s 2>&1
      fi
      ;;
    *)
      echo "[FAIL] 未知 RUNTIME=$RUNTIME（只支持 k8s / docker）" >&2; return 2 ;;
  esac
}

# 从 stdin 读内容写到目标内的 $2（二进制安全，走 base64）
# 用法: base64 -w0 file | r_push <ip> /tmp/p2/x.sh
r_push() {
  local ip=$1 path=$2
  case "$RUNTIME" in
    k8s)
      local pod; pod=$(pod_by_ip "$ip")
      if [ -z "$pod" ]; then echo "[NO_TARGET] $ip" >&2; return 127; fi
      kc exec -i "$pod" -- bash -c "base64 -d > '$path'"
      ;;
    docker)
      if [ -n "$DOCKER_SSH" ]; then
        timeout "$RTIMEOUT" $DOCKER_SSH $DOCKER_SSH_OPTS "$ip" \
          "docker exec -i $DOCKER_CTN bash -c 'base64 -d > $path'"
      else
        timeout "$RTIMEOUT" docker exec -i "$DOCKER_CTN" bash -c "base64 -d > '$path'"
      fi
      ;;
  esac
}

# 目标是否就绪：k8s 有对应 Pod / docker 容器在 Running
r_check() {
  local ip=$1 st=""
  case "$RUNTIME" in
    k8s)
      [ -n "$(pod_by_ip "$ip")" ]
      ;;
    docker)
      if [ -n "$DOCKER_SSH" ]; then
        st=$(timeout 15 $DOCKER_SSH $DOCKER_SSH_OPTS "$ip" \
             "docker inspect -f '{{.State.Running}}' $DOCKER_CTN" 2>/dev/null | tr -d '\r')
      else
        st=$(timeout 15 docker inspect -f '{{.State.Running}}' "$DOCKER_CTN" 2>/dev/null)
      fi
      [ "$st" = "true" ]
      ;;
  esac
}

# 表头标签（打印用）
r_label() {
  case "$RUNTIME" in
    k8s) echo "POD" ;;
    *)   echo "容器" ;;
  esac
}

# 在【宿主机】上执行一段脚本（不进入容器）
# docker 模式下用来 docker run / docker inspect；k8s 模式下等同本机执行
h_exec() {
  local ip=$1; shift
  local script="$*"
  if [ "$RUNTIME" != "docker" ]; then
    printf '%s' "$script" | bash -s
    return
  fi
  if [ -n "$DOCKER_SSH" ]; then
    printf '%s' "$script" | timeout "${H_TIMEOUT:-90}" $DOCKER_SSH $DOCKER_SSH_OPTS "$ip" bash -s 2>&1
  else
    printf '%s' "$script" | timeout "${H_TIMEOUT:-90}" bash -s 2>&1
  fi
}

# ---- node.conf 解析 ----
# 格式：<P|D> <实例号> <IP>
all_ips()      { awk '($1=="P"||$1=="D"){print $3}' "$CONF" 2>/dev/null; }
prefill_ips()  { awk '$1=="P"{print $3}' "$CONF" 2>/dev/null; }
decode_ips()   { awk '$1=="D"{print $3}' "$CONF" 2>/dev/null; }
prefill_n()    { awk '$1=="P"{c++} END{print c+0}' "$CONF" 2>/dev/null; }
decode_n()     { awk '$1=="D"{c++} END{print c+0}' "$CONF" 2>/dev/null; }
# 实例个数（不是节点数）
prefill_inst() { awk '$1=="P"{print $2}' "$CONF" 2>/dev/null | sort -u | wc -l; }
decode_inst()  { awk '$1=="D"{print $2}' "$CONF" 2>/dev/null | sort -u | wc -l; }
# 每个实例的第一行是 master（rank 0）。router 只挂这些，/flush_cache 也只在这里有效。
prefill_heads() { awk '$1=="P" && !seen[$2]++{print $3}' "$CONF" 2>/dev/null; }
decode_heads()  { awk '$1=="D" && !seen[$2]++{print $3}' "$CONF" 2>/dev/null; }
# 该 IP 是否为所属实例的 master
is_head() {
  local ip=$1 inst
  inst=$(awk -v ip="$ip" '$3==ip{print $1" "$2; exit}' "$CONF" 2>/dev/null)
  [ -z "$inst" ] && return 1
  local head
  head=$(awk -v r="${inst% *}" -v i="${inst#* }" '$1==r && $2==i{print $3; exit}' "$CONF" 2>/dev/null)
  [ "$head" = "$ip" ]
}

# ---- 探测 ----

# 唯一可信的存活判据：/flush_cache 真正走 scheduler
# 输出 "<http_code> <time_total>"
flush_probe() {
  curl -s -m 25 -o /dev/null -w '%{http_code} %{time_total}' \
    -X POST "http://$1:$API_PORT/flush_cache" 2>/dev/null
}

# 下面四个探针统一收 IP（不接收 pod 名），内部走 r_exec，k8s/docker 都适用。

# 进程数判据（实测基线，2026-11）：
#   实例 master 节点：20-24
#   实例非 master 节点：5-6
# 返回 1-2 且持续不动 = 卡在初始化或已阻塞
proc_count() {
  local count
  count=$(RTIMEOUT=20 r_exec "$1" "command -v pgrep >/dev/null || exit 2; pgrep -fc '[s]glang' || test \$? = 1" 2>/dev/null) || return 1
  count=$(printf '%s' "$count" | tr -d '\r')
  [[ "$count" =~ ^[0-9]+$ ]] || return 1
  echo "$count"
}

# CPU 时间采样，用于区分「加载中」与「阻塞」
cpu_time() {
  RTIMEOUT=20 r_exec "$1" \
    "ps -o time= -p \$(pgrep -f '[s]glang serve' | head -1) 2>/dev/null" 2>/dev/null \
    | tr -d '\r' | grep -oE '[0-9]+:[0-9]+:[0-9]+' | head -1
}

# 存储读测试：能读到 node.conf 第一行 = OK
storage_read_ok() {
  local r
  r=$(RTIMEOUT=20 r_exec "$1" "timeout 8 head -1 $CONF 2>/dev/null" 2>/dev/null | tr -d '\r')
  [ -n "$(echo "$r" | tr -d '[:space:]')" ] && echo OK || echo FAIL
}

# 模型目录条目数：期望 > 20，返回 0 即存储故障
model_entries() {
  RTIMEOUT=20 r_exec "$1" "timeout 8 ls $MODEL_PATH 2>/dev/null | wc -l" 2>/dev/null \
    | tr -d '\r' | grep -oE '^[0-9]+' | head -1
}

# 显存已用（GB）。优先 sysfs（无依赖、纯数字），退回 hy-smi。
# 失败返回空 —— 调用方据此显示 "?"，不要当成 0。
vram_used() {
  RTIMEOUT=20 r_exec "$1" '
    t=0; n=0
    for f in /sys/class/drm/card*/device/mem_info_vram_used; do
      [ -r "$f" ] || continue
      v=$(cat "$f" 2>/dev/null)
      [ -n "$v" ] && { t=$((t+v)); n=$((n+1)); }
    done
    if [ "$n" -gt 0 ]; then echo "SYSFS $((t/1073741824))"; exit 0; fi
    if command -v hy-smi >/dev/null 2>&1; then
      hy-smi --showmeminfo vram 2>/dev/null \
        | awk "/[Vv][Rr][Aa][Mm]/{for(i=1;i<=NF;i++) if(\$i ~ /^[0-9]+\$/) {s+=\$i; c++; break}} END{if(c>0) print \"HYSMI \" int(s/c/1024)}"
    fi' 2>/dev/null | tr -d '\r' | grep -G '^\(SYSFS\|HYSMI\) [0-9]' | awk '{print $2}' | head -1
}

# 内存 已用/总量（GB），形如 "183/1023"
mem_gb() {
  RTIMEOUT=20 r_exec "$1" \
    "free -g 2>/dev/null | awk '/^Mem:/{print \$3\"/\"\$2}'" 2>/dev/null \
    | tr -d '\r' | grep -E '^[0-9]+/[0-9]+$' | head -1
}

# 1 分钟平均负载
load1() {
  RTIMEOUT=20 r_exec "$1" "cut -d' ' -f1 /proc/loadavg 2>/dev/null" 2>/dev/null \
    | tr -d '\r' | grep -E '^[0-9.]+$' | head -1
}

# 实例是否"活着在动"：返回 live / idle / unknown
# 判据：有 sglang 进程且 4 秒内 CPU 时间增长 = 在算（加载或服务），不是在卡死
activity() {
  local ip=$1 n t1 t2
  n=$(proc_count "$ip")
  [ -z "$n" ] && { echo unknown; return; }
  [ "$n" = "0" ] && { echo idle; return; }
  t1=$(cpu_time "$ip")
  sleep 4
  t2=$(cpu_time "$ip")
  if [ -z "$t1" ] || [ -z "$t2" ]; then echo unknown; return; fi
  [ "$t1" = "$t2" ] && echo idle || echo live
}
