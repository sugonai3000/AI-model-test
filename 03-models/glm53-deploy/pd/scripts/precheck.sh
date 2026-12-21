#!/bin/bash
# 前置检查 —— 启动 GLM-5.3 之前必须先跑这个
#
# 检查项：
#   1. kubectl 与 node.conf 可用性
#   2. 镜像是否是能跑 GLM-5.3 的海光版（每个实例 master 抽样）
#   3. ParaStor 挂载在 GPU 节点上是否可读（最关键的拦截项）
#   4. 模型权重目录是否可枚举
#   5. 是否有残留 sglang 进程
#   6. 是否有其他评测任务占用算力
#   7. router 是否可达、后端数量
#
# 退出码：0 = READY；2 = STORAGE FAIL（不要启动）；3 = 环境异常；4 = 镜像不满足要求

DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"

# 注意：不用 mktemp -d，某些环境下返回空字符串会把文件写到根目录
WORK=/tmp/pre_$$
mkdir -p "$WORK" || { echo "无法创建临时目录 $WORK"; exit 3; }
trap 'rm -rf "$WORK"' EXIT

FAIL=0

echo "=============== 前置检查 $(date '+%F %T') ==============="

# ---------- 1. 基础环境 ----------
echo ""
echo "--- 1. 基础环境"
echo "  运行时       : $RUNTIME"
case "$RUNTIME" in
  k8s)
    source /etc/profile 2>/dev/null
    KUBECTL=$(command -v kubectl 2>/dev/null)
    if [ -z "$KUBECTL" ]; then
      echo "  [FAIL] kubectl 不可用（注意：/opt/kube/bin/kubectl 不可执行，需 source /etc/profile）"
      echo "         本机若只有 docker，把 config.env 的 RUNTIME 改成 docker 再试"
      exit 3
    fi
    echo "  kubectl      : $KUBECTL"
    ;;
  docker)
    if [ -n "$DOCKER_SSH" ]; then
      _b=${DOCKER_SSH%% *}
      if ! command -v "$_b" >/dev/null 2>&1; then
        echo "  [FAIL] 找不到通道命令: $_b（config.env 的 DOCKER_SSH）"
        exit 3
      fi
      echo "  通道         : $DOCKER_SSH <ip> → docker exec"
    else
      if ! command -v docker >/dev/null 2>&1; then
        echo "  [FAIL] 本机没有 docker（DOCKER_SSH 为空表示本机模式）"
        exit 3
      fi
      echo "  通道         : 本机 docker exec（DOCKER_SSH 为空）"
    fi
    echo "  容器名       : $DOCKER_CTN"
    ;;
  *)
    echo "  [FAIL] RUNTIME=$RUNTIME 不支持（只支持 k8s / docker）"
    exit 3
    ;;
esac

if [ ! -f "$CONF" ]; then
  echo "  [FAIL] node.conf 不存在: $CONF"
  exit 3
fi
echo "  node.conf    : $CONF"
echo "  拓扑         : P=$(prefill_n) 节点 / D=$(decode_n) 节点 / 共 $(all_ips | wc -l) 节点"
echo "  prefill head : $(prefill_heads | tr '\n' ' ')"
echo "  decode  head : $(decode_heads | tr '\n' ' ')"

# ---------- 2. 镜像自检（每个实例 master 抽样，不逐节点跑） ----------
echo ""
echo "--- 2. 镜像自检（抽样：每个实例 master）"
echo "    判据：sglang 存在且是海光版（源码含 SGLANG_HCU_）、DTK 可 import torch、RDMA 已直通"
IMGSCRIPT="$UPLOAD_DEST/check_image.sh"
IMGFAIL=0
IMGN=0
img_one() {
  local ip=$1
  RTIMEOUT=90 r_exec "$ip" "bash $IMGSCRIPT -q 2>&1" 2>/dev/null | tr -d '\r' > "$WORK/img_$ip"
  echo "$?" > "$WORK/imgrc_$ip"
}
for ip in $(prefill_heads) $(decode_heads); do
  r_check "$ip" || continue
  IMGN=$((IMGN+1))
  img_one "$ip" &
done
wait

if [ "$IMGN" = "0" ]; then
  echo "  [WARN] 没有可用的实例 master，跳过"
else
  for ip in $(prefill_heads) $(decode_heads); do
    f="$WORK/img_$ip"
    [ -f "$f" ] || continue
    if grep -q "No such file" "$f" 2>/dev/null; then
      echo "  $ip  [WARN] 远端没有 $IMGSCRIPT（本次未上传 check_image.sh，跳过）"
      continue
    fi
    fails=$(grep -E '^\s+\[FAIL\]' "$f" 2>/dev/null | grep -v '项致命问题' | sed 's/^[[:space:]]*//' )
    verdict=$(grep -E '\[(PASS|FAIL)\] (无致命项|.*项致命)' "$f" 2>/dev/null | tail -1 | sed 's/^[[:space:]]*//')
    if [ -n "$fails" ]; then
      IMGFAIL=1
      echo "  $ip  ${verdict:-[FAIL]}"
      echo "$fails" | sed 's/^/      /'
    else
      echo "  $ip  ${verdict:-[PASS]}"
    fi
  done
fi

# ---------- 2b. IB 设备完整性（PD 的 KV 传输靠它，缺卡只在打流量时才炸） ----------
# 实测教训（POD5 p5c9）：节点重启后 4 张 IB 卡在 PCI 层就没枚举出来，只剩 shca_3。
# 引擎照常启动、/flush_cache 也回 200，但第一个真实请求走 KV 传输时报
# "Failed to send kv chunk ... KVTransferError" + 60s 超时，scheduler 随后
# 100% CPU 空转、该实例假死。启动阶段完全看不出来，只有打流量才暴露。
echo ""
echo "--- 2b. IB 设备完整性（对照 --disaggregation-ib-device）"
REQ_IB=$(grep -ohE -- '--disaggregation-ib-device[[:space:]]+[a-z0-9_,]+' "$WS/p.sh" "$WS/d.sh" 2>/dev/null | head -1 | awk '{print $2}')
REQ_IB=${REQ_IB:-shca_0,shca_1,shca_2,shca_4}
echo "    要求设备: $REQ_IB"
IBFAIL=0
ib_probe() {
  local ip=$1
  RTIMEOUT=20 r_exec "$ip" "ls /sys/class/infiniband 2>/dev/null | tr '\\n' ','" 2>/dev/null | tr -d '\r\n' > "$WORK/ib_$ip"
}
for ip in $(all_ips); do
  r_check "$ip" && ib_probe "$ip" &
done
wait
printf "  %-16s %-6s %s\n" "IP" "设备数" "对照结果"
for ip in $(all_ips); do
  got=$(cat "$WORK/ib_$ip" 2>/dev/null)
  n=$(printf '%s' "$got" | tr ',' '\n' | grep -c . || true)
  MISS=""
  IFS=',' read -ra _req <<< "$REQ_IB"
  for d in "${_req[@]}"; do
    case ",$got" in *",$d,"*) ;; *) MISS="$MISS $d" ;; esac
  done
  if [ -n "$MISS" ]; then
    printf "  %-16s %-6s %s\n" "$ip" "$n" "缺:$MISS  <- KV 传输必挂"
    IBFAIL=1
  else
    printf "  %-16s %-6s %s\n" "$ip" "$n" "OK"
  fi
done
if [ "$IBFAIL" = "1" ]; then
  echo "    [FAIL] 有节点缺 IB 设备：引擎能起来，但一打流量就 KVTransferError、实例假死。"
  echo "           该节点自查：lspci -d ::0207 | wc -l   （正常为 5）"
  echo "           少于 5 = PCI 层没枚举到卡，重启（最好冷重启）后再试；仍不行走硬件报修。"
  FAIL=1
fi


# ---------- 3. 存储可读性（每节点一次 exec，并行） ----------
echo ""
echo "--- 3. ParaStor 挂载可读性（并行探测）"

probe_one() {
  local ip=$1
  local out
  out=$(RTIMEOUT=30 r_exec "$ip" \
    "timeout 8 head -1 '$CONF' >/dev/null 2>&1 && echo READ_OK || echo READ_FAIL; timeout 8 ls '$MODEL_PATH' 2>/dev/null | wc -l" 2>/dev/null)
  local rd n
  # 不按行号取：ssh banner 会插在输出最前面，按行号取会把 banner 当结果
  # （实测 POD5 p5c9 因此误报 STORAGE FAIL，容器里其实 150 条目可读）。
  case "$out" in
    *READ_OK*) rd=READ_OK ;;
    *)         rd=READ_FAIL ;;
  esac
  n=$(printf '%s\n' "$out" | tr -d '\r' | grep -oE '^[0-9]+$' | tail -1 || true)
  echo "$ip|${rd:-READ_FAIL}|${n:-0}" > "$WORK/$ip"
}

for ip in $(all_ips); do
  if ! r_check "$ip"; then
    echo "$ip|NO_TARGET|-" > "$WORK/$ip"
    continue
  fi
  probe_one "$ip" &
done
wait

printf "  %-16s %-9s %-9s %-13s %s\n" "IP" "读node" "模型条目" "判定" "$(r_label)"
for ip in $(all_ips); do
  line=$(cat "$WORK/$ip" 2>/dev/null)
  rd=$(echo "$line" | cut -d'|' -f2)
  n=$(echo "$line" | cut -d'|' -f3)
  name=$(r_name "$ip")
  if [ "$rd" = "NO_TARGET" ]; then
    mark="NO_TARGET"; FAIL=1
  elif [ "$rd" != "READ_OK" ] || [ "$n" = "0" ] || [ -z "$n" ]; then
    mark="STORAGE FAIL"; FAIL=1
  else
    mark="OK"
  fi
  printf "  %-16s %-9s %-9s %-13s %s\n" "$ip" "$rd" "${n:-?}" "$mark" "$name"
done

# ---------- 3b. 权重路径一致性 ----------
# p.sh / d.sh 里写的是 MODEL_PATH=${MODEL_PATH:-内置默认}，而 pd-launch.sh 明确 exec ./p.sh
# 不传环境变量。真正让 config.env 生效的是 launch_all.sh 里的 export。
# 这里把两边打出来，避免"改了 config.env 却以为脚本也跟着变"。
echo ""
echo "--- 3b. 权重路径（config.env vs 脚本内置默认）"
_PROBE=$(all_ips | tr ' ' '\n' | grep -v '^$' | head -1)
_PSDEF=""
_PSRAW=""
if [ -n "$_PROBE" ]; then
  # 抓整行回来在本地解析，兼容两种写法：
  #   MODEL_PATH=${MODEL_PATH:-/model/x}      （原版）
  #   MODEL_PATH=/data/weights                （有人改成裸值）
  _PSRAW=$(RTIMEOUT=20 r_exec "$_PROBE" \
    "grep -m1 '^[[:space:]]*MODEL_PATH=' $WS/p.sh 2>/dev/null" 2>/dev/null | tr -d '\r' | tail -1)
fi
if [ -n "$_PSRAW" ]; then
  _PSDEF=$(printf '%s' "$_PSRAW" \
    | sed -e 's/^[^=]*=//' -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'\$//" \
          -e 's/^\${MODEL_PATH:-//' -e 's/}$//')
fi
echo "  config.env : $MODEL_PATH"
if [ -z "$_PSDEF" ]; then
  echo "  脚本内置   : [?] 读不到 $WS/p.sh 里的 MODEL_PATH（跳过比对）"
elif [ "$_PSDEF" = "$MODEL_PATH" ]; then
  echo "  脚本内置   : $_PSDEF   （一致）"
else
  echo "  脚本内置   : $_PSDEF"
  echo "  [WARN] 两者不一致。launch_all.sh 启动时会 export MODEL_PATH 覆盖，所以以 config.env 为准；"
  echo "         但手工直接跑 p.sh / d.sh / route.sh 时用的是脚本内置那个，注意别搞错。"
fi

# ---------- 4. 残留进程 ----------
echo ""
echo "--- 4. 存量 sglang 进程（全新启动前应全为 0）"
echo "    参考：正在服务的存量实例，master 20-24 / 非 master 5-6"
for ip in $(all_ips); do
  r_check "$ip" || continue
  n=$(proc_count "$ip")
  printf "  %-16s %s\n" "$ip" "${n:-?}"
done

# ---------- 5. 其他评测任务 ----------
echo ""
echo "--- 5. 其他评测任务"
OTHER=$(pgrep -af 'evalscope|benchmark_serving|acb exec' 2>/dev/null | grep -v 'pgrep' | head -5)
if [ -n "$OTHER" ]; then
  echo "  [WARN] 发现可能占用算力的进程："
  echo "$OTHER" | sed 's/^/    /'
else
  echo "  无"
fi

# ---------- 6. router ----------
echo ""
echo "--- 6. router $ROUTER"
INFO=$(curl -s -m 6 "http://$ROUTER/get_server_info" 2>/dev/null)
if [ -z "$INFO" ]; then
  echo "  [WARN] $ROUTER 无响应（不影响引擎启动，但客户端无法接入）"
else
  WC=$(echo "$INFO" | grep -o '"workers_count"[^,}]*' | grep -o '[0-9]*' | head -1)
  echo "  workers_count = ${WC:-?}"
  echo "$INFO" | head -2 | sed 's/^/  /'
fi

# ---------- 结论 ----------
echo ""
echo "=============== 结论 ==============="
if [ "$IMGFAIL" = "1" ]; then
  echo "  [IMAGE FAIL] 镜像不满足要求，启动必然失败（或能起来但开关全失效）。"
  echo ""
  echo "  最常见两个："
  echo "    - 没有 sglang / 有但不是海光版 → p.sh 的 SGLANG_HCU_* 全是废的"
  echo "    - 没 /dev/infiniband → 容器没直通 RDMA，是容器参数问题不是镜像问题"
  echo ""
  echo "  k8s 模式：镜像由平台 Pod spec 决定，本 skill 改不了。要求平台按下面这颗重开 Pod："
  echo "    ${DOCKER_IMAGE:-（config.env 未配置）}"
  echo "  docker 模式：config.env 的 DOCKER_IMAGE 已经是上面这颗，docker_up.sh --recreate 重建容器。"
  echo "  详见 references/image-requirements.md 第五节症状表。"
  exit 4
fi
if [ "$FAIL" = "1" ]; then
  echo "  [STORAGE FAIL] 有节点读不到 /public/home 或模型目录为空。"
  echo ""
  echo "  典型含义：ParaStor 客户端挂载在 GPU 节点上失效。"
  echo "    - 现象：head node.conf 挂住不返回；ls 模型目录返回 0"
  echo "    - 后果：任何新 sglang 实例都起不来（卡在 getdents64）"
  echo "    - 容器内无解，mount -o remount 也会挂住"
  echo "    - 需存储/系统管理员在 GPU 节点上重启 ParaStor 客户端"
  echo ""
  echo "  对照：若 ai01 上能正常读 $CONF，则存储集群本身是活的，"
  echo "        问题在节点侧客户端挂载。"
  exit 2
fi
echo "  [READY] 可以启动。执行: bash $DIR/launch_all.sh"
exit 0
