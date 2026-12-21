#!/bin/bash
# 存活验证 —— 唯一可信的判据是 /flush_cache，不是 /health
#
# 用法：
#   bash verify.sh            # 全量验证
#   bash verify.sh --no-flush # 跳过 flush（压测进行中不要 flush，会清 KV 缓存）
#
# 为什么不能用 /health：
#   p.sh 设置了 SGLANG_ENABLE_HEALTH_ENDPOINT_GENERATION=0，
#   /health 退化为纯 HTTP 层探测，不检查 scheduler 主循环。
#   实例 scheduler 僵死后 /health 仍返回 200、耗时 1ms，
#   router 因此永远不摘除它，请求永久挂起。
#
# 副作用提示：
#   /flush_cache 会清空该实例的 RadixAttention 前缀缓存。
#   压测/评测进行中不要调用，否则后续请求全部退化为冷启动。

DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"

DO_FLUSH=1
[ "$1" = "--no-flush" ] && DO_FLUSH=0

WORK=/tmp/verify_$$
mkdir -p "$WORK" || { echo "无法创建临时目录 $WORK"; exit 3; }
trap 'rm -rf "$WORK"' EXIT
FAIL=0

echo "=============== 存活验证 $(date '+%F %T') ==============="

# ---------- 1. 进程数 ----------
echo ""
echo "--- 1. 进程数（master 20-24，非 master 5-6；1-2 表示仍在初始化或已卡死）"
printf "  %-16s %-7s %s\n" "IP" "procs" "$(r_label)"
for ip in $(all_ips); do
  if ! r_check "$ip"; then
    printf "  %-16s %-7s %s\n" "$ip" "-" "NO_TARGET"; FAIL=1; continue
  fi
  n=$(proc_count "$ip")
  printf "  %-16s %-7s %s\n" "$ip" "${n:-?}" "$(r_name "$ip")"
done

# ---------- 2. /flush_cache（关键） ----------
echo ""
if [ "$DO_FLUSH" = "1" ]; then
  echo "--- 2. /flush_cache（真正走 scheduler，唯一可信判据）"
  echo "    只在实例 master 节点有效；非 master 节点该端点返回 404（实测）"
  FLUSH_TARGETS="$(prefill_heads) $(decode_heads)"
  for ip in $FLUSH_TARGETS; do
    ( r=$(flush_probe "$ip"); echo "$ip $r" > "$WORK/$ip" ) &
  done
  wait

  printf "  %-16s %-6s %-9s %s\n" "IP" "code" "耗时(s)" "判定"
  for ip in $FLUSH_TARGETS; do
    line=$(cat "$WORK/$ip" 2>/dev/null)
    code=$(echo "$line" | awk '{print $2}')
    t=$(echo "$line" | awk '{print $3}')
    if [ "$code" = "200" ]; then
      verdict="OK"
    elif [ "$code" = "000" ]; then
      verdict="FAIL 连接失败（实例未启动）"; FAIL=1
    elif [ -z "$code" ]; then
      verdict="FAIL 无响应（scheduler 僵死）"; FAIL=1
    else
      verdict="FAIL code=$code"; FAIL=1
    fi
    printf "  %-16s %-6s %-9s %s\n" "$ip" "${code:-?}" "${t:-?}" "$verdict"
  done
else
  echo "--- 2. /flush_cache 已跳过（--no-flush）"
fi

# ---------- 3. /health 对照 ----------
echo ""
echo "--- 3. /health（仅作对照，不可作为判据）"
for ip in $(all_ips); do
  h=$(curl -s -m 3 -o /dev/null -w '%{http_code}' "http://$ip:$API_PORT/health" 2>/dev/null)
  printf "  %-16s %s\n" "$ip" "$h"
done

# ---------- 4. router ----------
echo ""
echo "--- 4. router $ROUTER"
INFO=$(curl -s -m 6 "http://$ROUTER/get_server_info" 2>/dev/null)
if [ -z "$INFO" ]; then
  echo "  [FAIL] 无响应"; FAIL=1
else
  WC=$(echo "$INFO" | grep -o '"workers_count"[^,}]*' | grep -o '[0-9]*' | head -1)
  EXP=$(( $(prefill_inst) + $(decode_inst) ))
  echo "  workers_count = ${WC:-?}（期望 $EXP = prefill 实例 $(prefill_inst) + decode 实例 $(decode_inst)）"
  echo "$INFO" | head -3 | sed 's/^/  /'
fi

# ---------- 5. 端到端短请求 ----------
echo ""
echo "--- 5. 端到端短请求（经 router）"
M=$(curl -s -m 8 "http://$ROUTER/v1/models" 2>/dev/null \
    | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
if [ -z "$M" ]; then
  echo "  [WARN] 取不到模型 id，跳过"
else
  echo "  model = $M"
  t0=$(date +%s%N)
  R=$(curl -s -m 90 "http://$ROUTER/v1/chat/completions" \
      -H 'Content-Type: application/json' \
      -d "{\"model\":\"$M\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":8}" 2>/dev/null)
  t1=$(date +%s%N)
  ms=$(( (t1 - t0) / 1000000 ))
  if echo "$R" | grep -q '"choices"'; then
    echo "  OK  ${ms} ms"
  else
    echo "  [FAIL] ${ms} ms，响应: $(echo "$R" | head -c 200)"
    FAIL=1
  fi
fi

# ---------- 结论 ----------
echo ""
echo "=============== 结论 ==============="
if [ "$FAIL" = "1" ]; then
  echo "  [NOT READY] 有实例不可用，见上面标注 FAIL 的项。"
  echo ""
  echo "  排查顺序："
  echo "    1. 该 IP 上的引擎日志：看 launch_all 打印的 LOG_DIR 下 start_<ip>.log"
  echo "       （k8s 在容器内 /tmp/glm53_launch_*；docker 在 \$WS/logs/launch_*，跳板机可直接看）"
  echo "    2. 进程数是否达到 master 20-24 / 非 master 5-6，CPU 时间是否在增长（不增长=阻塞）"
  echo "    3. 存储是否可读：bash $DIR/precheck.sh"
  exit 1
fi
echo "  [READY] 全部实例可用，可以下发评测/压测。"
echo ""
echo "  注意：flush 已清空前缀缓存，首批请求会是冷启动，属正常。"
exit 0
