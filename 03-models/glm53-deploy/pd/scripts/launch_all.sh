#!/bin/bash
# 全量启动 GLM-5.3 的 PD 分离服务（标准路径）
#
# 前置：先跑 precheck.sh，确认 STORAGE OK
#
# 用法：
#   bash launch_all.sh                    # 启动全部节点（实例间并行下发）
#   bash launch_all.sh --force            # 跳过「存量实例还在动」拦截，强制重启
#   bash launch_all.sh --serial           # 串行下发（排查用；默认并行）
#   bash launch_all.sh --only <IP,IP>     # 只重拉某个实例
#   bash launch_all.sh --skip-precheck    # 跳过前置检查（不推荐）
#
# 设计要点（都踩过坑）：
#   * setsid 必须在【目标内部】执行，否则会话一断，容器内进程跟着退出
#   * 同一实例内 master 先下发、worker 紧跟 —— 间隔太久 rank0 等不齐，
#     握手超时，表现为「起来了但一直不聚合」
#   * 不同实例之间并行下发（P1/P2/D1 互不依赖），把串行等待从几十秒压到几秒
#   * 启动前先看存量实例是否还在算（CPU 时间在涨）：初次加载权重 40 分钟以上，
#     不能因为"日志不动"就当卡死杀掉重来
#
# 日志目录用 LOG_DIR（部署前必须向使用者确认），留空则自动落：
#   k8s   : 容器内 /tmp/glm53_launch_<时间戳>
#   docker: $WS/logs/launch_<时间戳>（共享存储，跳板机可读）

DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"

# ---------- 日志目录（使用者指定优先；没指定则按秒打时间戳，永不覆盖） ----------
if [ -z "$LOG_DIR" ]; then
  if [ "$RUNTIME" = "k8s" ]; then
    LOG_DIR=/tmp/glm53_launch_$(date +%m%d_%H%M%S)
  else
    LOG_DIR=$WS/logs/launch_$(date +%m%d_%H%M%S)
  fi
fi
mkdir -p "$LOG_DIR" 2>/dev/null || { echo "[FAIL] 日志目录不可写: $LOG_DIR"; exit 3; }

ONLY=""
SKIP_CHECK=0
FORCE=0
SERIAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --only) ONLY="$2"; shift 2 ;;
    --skip-precheck) SKIP_CHECK=1; shift ;;
    --force) FORCE=1; shift ;;
    --serial) SERIAL=1; shift ;;
    -h|--help) awk 'NR>1 && /^DIR=/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 1 ;;
  esac
done

# ---------- 前置检查 ----------
if [ "$SKIP_CHECK" = "0" ] && [ -z "$ONLY" ]; then
  bash "$DIR/precheck.sh"
  rc=$?
  if [ "$rc" = "2" ]; then
    echo ""
    echo "前置检查未通过（STORAGE FAIL），已中止启动。"
    exit 2
  fi
  [ "$rc" != "0" ] && { echo "前置检查异常，已中止。"; exit "$rc"; }
fi

# ---------- 拓扑一致性 ----------
# pd-launch.sh 读的是工作区里的 node.conf；本 skill 生成的副本若不一致，
# 会出现「检查用 A 拓扑、启动用 B 拓扑」的错配，请求打到不存在的节点。
WS_CONF="$WS/models/$MODEL/node.conf"
if [ -f "$UPLOAD_DEST/node.conf" ] && [ -f "$WS_CONF" ]; then
  if ! diff <(awk '($1=="P"||$1=="D"){print $1,$2,$3}' "$UPLOAD_DEST/node.conf") \
             <(awk '($1=="P"||$1=="D"){print $1,$2,$3}' "$WS_CONF") >/dev/null 2>&1; then
    echo "[ABORT] 拓扑文件不一致："
    echo "    $UPLOAD_DEST/node.conf        （本 skill 生成的）"
    echo "    $WS_CONF   （pd-launch.sh 实际读取的）"
    echo ""
    echo "  先执行下面之一，再重跑："
    echo "    bash $DIR/init_conf.sh --from $UPLOAD_DEST/node.conf --apply"
    echo "    bash $DIR/launch_local.sh --all   # 绕行，把本地 node.conf 推进容器"
    exit 4
  fi
fi

# ---------- 目标节点 ----------
if [ -n "$ONLY" ]; then
  TARGETS=$(echo "$ONLY" | tr ',' '\n')
else
  TARGETS=$(all_ips)
fi

# TARGETS 是多行，压成单行再匹配
in_targets() {
  case " $(echo $TARGETS) " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

echo ""
echo "=============== 启动 $(date '+%F %T') ==============="
echo "工作区  : $WS"
echo "日志目录: $LOG_DIR"
if [ "$SERIAL" = "1" ]; then
  echo "下发方式: 串行"
else
  echo "下发方式: 并行（实例间并行，实例内 master→worker）"
fi
echo ""

WORK=/tmp/launch_$$
mkdir -p "$WORK" || { echo "无法创建临时目录 $WORK"; exit 3; }
trap 'rm -rf "$WORK"' EXIT

# ============================================================
#  0. 存量活动检测 —— 防止把「正在加载」当「卡死」杀掉
# ============================================================
# 初次启动要读 FP8 权重，40 分钟往上，期间日志长时间不增长是正常的。
# 唯一可信的区分办法：CPU 时间是否还在涨（再配合显存/内存一起看）。
if [ "$FORCE" = "0" ]; then
  echo "--- 0. 存量实例活动检测（4 秒采样）"
  probe_live() {
    local ip=$1 n t1 t2 v m st
    if ! r_check "$ip"; then echo "$ip|NONE|0|-|-|-|-" > "$WORK/l_$ip"; return; fi
    n=$(proc_count "$ip")
    if [ -z "$n" ] || [ "$n" = "0" ]; then
      v=$(vram_used "$ip"); m=$(mem_gb "$ip")
      echo "$ip|CLEAN|0|-|-|${v:--}|${m:--}" > "$WORK/l_$ip"; return
    fi
    t1=$(cpu_time "$ip")
    sleep 4
    t2=$(cpu_time "$ip")
    v=$(vram_used "$ip")
    m=$(mem_gb "$ip")
    if [ -n "$t1" ] && [ -n "$t2" ] && [ "$t1" != "$t2" ]; then st="LIVE"; else st="STUCK"; fi
    echo "$ip|$st|$n|${t1:--}|${t2:--}|${v:--}|${m:--}" > "$WORK/l_$ip"
  }
  for ip in $TARGETS; do probe_live "$ip" & done
  wait

  LIVEN=0
  printf "  %-16s %-7s %-8s %-10s %-10s %-8s %s\n" "IP" "procs" "state" "cpu-before" "cpu-after" "VRAM(GB)" "MEM(GB)"
  for ip in $TARGETS; do
    line=$(cat "$WORK/l_$ip" 2>/dev/null)
    st=$(echo "$line" | cut -d'|' -f2)
    n=$(echo "$line" | cut -d'|' -f3)
    t1=$(echo "$line" | cut -d'|' -f4)
    t2=$(echo "$line" | cut -d'|' -f5)
    v=$(echo "$line" | cut -d'|' -f6)
    m=$(echo "$line" | cut -d'|' -f7)
    case "$st" in
      LIVE)  mark="LIVE";  LIVEN=$((LIVEN+1)) ;;   # 在算（加载或服务）
      STUCK) mark="STALL" ;;                        # 有进程但不动
      CLEAN) mark="CLEAN" ;;                        # 无进程
      *)     mark="NO_TGT" ;;
    esac
    printf "  %-16s %-7s %-8s %-10s %-10s %-8s %s\n" "$ip" "${n:--}" "$mark" "$t1" "$t2" "$v" "$m"
  done
  echo "        （LIVE=在算  STALL=有进程但不动  CLEAN=无进程）"

  if [ "$LIVEN" -gt 0 ]; then
    echo ""
    echo "[ABORT] 有 $LIVEN 个节点上存在正在计算的实例（CPU 时间在增长）。"
    echo ""
    echo "  下面两种情况都别急着重启："
    echo "    * 下发到现在不足 15 分钟        → 正常情况下还没起完"
    echo "    * 初次启动（要读权重）          → 40 分钟以上属正常"
    echo "      判据：显存占用持续上涨（权重正往显存里灌）"
    echo ""
    echo "  先看进度（两次采样直接给结论）："
    echo "    bash $DIR/watch.sh 120"
    echo ""
    echo "  确认是卡死（CPU 时间完全不动、显存也不再涨）之后，再加 --force："
    echo "    bash $DIR/launch_all.sh --force"
    exit 5
  fi
  echo ""
else
  echo "--- 0. 跳过存量检测（--force）"
  echo ""
fi

# ============================================================
#  1. 停止残留（并行）
# ============================================================
echo "--- 1. 停止残留 sglang"
pkill_one() {
  local ip=$1
  if ! r_check "$ip"; then echo "  $ip  [SKIP] 找不到$(r_label)"; return; fi
  r_exec "$ip" "pkill -9 -f '[s]glang'; sleep 2; echo remain=\$(pgrep -f '[s]glang' | wc -l)" 2>&1 \
    | tr -d '\r' | sed "s/^/  $ip  /"
}
for ip in $TARGETS; do pkill_one "$ip" > "$WORK/k_$ip" 2>&1 & done
wait
for ip in $TARGETS; do cat "$WORK/k_$ip" 2>/dev/null; done

# ============================================================
#  2. 等待端口释放
# ============================================================
echo ""
echo "--- 2. 等待端口释放"
for i in 1 2 3 4 5 6; do
  left=0
  for ip in $TARGETS; do
    r_check "$ip" || continue
    n=$(proc_count "$ip")
    [ -n "$n" ] && [ "$n" != "0" ] && left=$((left + n))
  done
  if [ "$left" = "0" ]; then echo "  已清空"; break; fi
  echo "  仍有 $left 个进程，等待 5s..."
  sleep 5
done

# ============================================================
#  3. 启动（实例间并行，实例内 master→worker 紧跟）
# ============================================================
# 为什么按实例分组而不是逐节点遍历：
#   * 同一实例 rank0 会阻塞等其他 rank 连上来，worker 晚太久就是握手超时
#   * 不同实例之间没有依赖，可以同时下发
echo ""
echo "--- 3. 下发启动（实例间并行，实例内按 node.conf 顺序）"

start_instance() {          # $1="P:1"  $2=输出文件
  local key=$1 out=$2 role inst ip
  role=${key%%:*}; inst=${key##*:}
  : > "$out"
  for ip in $(awk -v r="$role" -v n="$inst" '($1==r && $2==n){print $3}' "$CONF" 2>/dev/null); do
    in_targets "$ip" || continue
    if ! r_check "$ip"; then
      echo "  $ip  [SKIP] 找不到$(r_label)" >> "$out"
      continue
    fi
    # 只留 setsid fork 的 2 秒；组内连续下发，不再额外等待
    # 必须显式 export MODEL_PATH：p.sh / d.sh 里写的是 ${MODEL_PATH:-内置默认}，
    # pd-launch.sh 又明确"不碰环境变量"（exec ./p.sh），不 export 的话
    # config.env 里改的权重路径根本传不进去，脚本仍用自己内置的旧路径。
    # 两步下发（踩过的坑）：
    #   r_exec 走 `docker exec -i ... bash -s`，脚本是从【管道】喂进去的。
    #   如果直接在这段脚本里后台起进程（setsid nohup ... &），子进程会继承这根管道，
    #   抢读还没执行的剩余脚本，报
    #     nohup: 1: xxx: not found / nohup: 2: Syntax error: ";;" unexpected
    #   结果是该节点静默不起来、其它 rank 干等（POD5 实测 10 台里有 1 台中招）。
    #   所以先把命令落成容器内文件，再从文件执行——从文件读就不会抢 stdin。
    r_exec "$ip" \
      "printf 'export MODEL_PATH=%s\\ncd %s\\nexec bash pd-launch.sh %s start\\n' '$MODEL_PATH' '$WS' '$MODEL' > /tmp/pd_start_$ip.sh; chmod +x /tmp/pd_start_$ip.sh; echo script_ready" \
      >/dev/null 2>&1
    r_exec "$ip" \
      "setsid bash /tmp/pd_start_$ip.sh >$LOG_DIR/start_$ip.log 2>&1 </dev/null & sleep 2; echo spawned" \
      2>&1 | tr -d '\r' | sed "s/^/  $ip  /" >> "$out"
  done
}

INST_KEYS=$(awk '($1=="P"||$1=="D"){print $1":"$2}' "$CONF" 2>/dev/null | awk '!seen[$0]++')
IDX=0
for k in $INST_KEYS; do
  IDX=$((IDX+1))
  if [ "$SERIAL" = "1" ]; then
    start_instance "$k" "$WORK/s$IDX"
  else
    start_instance "$k" "$WORK/s$IDX" &
  fi
done
[ "$SERIAL" = "1" ] || wait
for j in $(seq 1 "$IDX"); do cat "$WORK/s$j" 2>/dev/null; done

# ============================================================
#  4. 确认已拉起
# ============================================================
echo ""
echo "--- 4. 确认进程已拉起（进程数 1-2 = 刚开始初始化，正常）"
sleep 12
confirm_one() {
  local ip=$1 n ct v
  r_check "$ip" || return
  n=$(proc_count "$ip")
  ct=$(cpu_time "$ip")
  v=$(vram_used "$ip")
  echo "$ip|${n:-?}|${ct:-?}|${v:--}" > "$WORK/c_$ip"
}
for ip in $TARGETS; do confirm_one "$ip" & done
wait
printf "  %-16s %-8s %-10s %s\n" "IP" "procs" "cpu" "显存GB"
for ip in $TARGETS; do
  line=$(cat "$WORK/c_$ip" 2>/dev/null)
  [ -z "$line" ] && continue
  printf "  %-16s %-8s %-10s %s\n" \
    "$(echo "$line" | cut -d'|' -f1)" "$(echo "$line" | cut -d'|' -f2)" \
    "$(echo "$line" | cut -d'|' -f3)" "$(echo "$line" | cut -d'|' -f4)"
done

echo ""
echo "=============== 已下发 $(date '+%F %T') ==============="
echo ""
echo "时间预期："
echo "  * 常规启动（权重已在页缓存）      5-15 分钟可服务"
echo "  * 初次启动 / 缓存被清（要读权重）  40 分钟以上，属正常"
echo ""
echo "  ** 期间不要重启服务 **。区分「在加载」和「卡住」看三个维度："
echo "     显存持续上涨 + CPU 时间持续增长 + 进程数稳定  = 在加载，等着"
echo "     三者全不动超过 10 分钟                        = 才考虑重启，先看日志"
echo ""
echo "接下来："
echo "  bash $DIR/watch.sh          # 单次采样"
echo "  bash $DIR/watch.sh 120      # 隔 120 秒采两次，直接给结论"
echo "  bash $DIR/verify.sh         # 加载完成后验证（以 /flush_cache 为准）"
echo ""
echo "启动日志：$LOG_DIR/start_<ip>.log   （引擎 stdout 就在这里）"
