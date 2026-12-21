#!/usr/bin/env bash
# GLM-5.3 w4a8 3P1D（POD5）环境 / 服务监控（只读）
#
# 用法（在能 root 免密 ssh 到 p5c0–p5c9 的节点上，例如 p5c6）：
#   bash w4a8_monitor.sh              # 巡检一次，FAIL>0 时退出码 1
#   bash w4a8_monitor.sh --watch 30   # 每 30s 巡检一次（Ctrl-C 退出）
#   ROUTER=http://172.20.2.21:30000 bash w4a8_monitor.sh
#
# 可覆盖环境变量：NODES / ROUTER / CONTAINER / MODEL / PR71_SHA / HY_MEM_WARN / HY_TEMP_WARN
#
# 只读范围（明确列出它访问什么）：
#   - 对 NODES（默认 p5c0–p5c9 = 172.20.2.21–30）逐台 root SSH（BatchMode，需已配置免密），
#     在远端执行只读命令：docker info / docker inspect / docker exec（ps、sha256sum、tail service.log）、
#     读取宿主机 /sys/class/infiniband/*/ports/*/state、以及一次 hy-smi 快照
#     （--showuse --showmemuse --showmeminfo vram --showtemp --showpower，只读 GPU 状态，不写文件）
#   - HTTP GET：ROUTER 的 /health、/workers、/v1/models；/workers 列出的每个 worker 的 /health
#   - 不会 POST、不发推理请求、不重启容器、不修改远端服务配置/文件
#     （注意：SSH_OPTS 为 StrictHostKeyChecking=accept-new；首次连新节点时 SSH 客户端可能在
#      运行脚本的这台机器上写/更新 ~/.ssh/known_hosts，属本地变化，不是远端变更）
# 频率：默认只执行一次；--watch N 则每 N 秒（默认 30s）重复上述全部访问，直到 Ctrl-C。
#
# 探测分层（每层单独报状态，不把“探测失败”误报成“服务异常”）：
#   SSH 连通 → Docker 可用 → 容器存在/运行 → launch_server 进程 → PR71/日志 → IB → hy-smi
#   - SSH 不通：[FAIL] SSH 不通（状态未采集，不代表容器或服务异常）
#   - Docker 不可用 / 容器不存在 / 容器状态查询失败：分别报对应原因，不再当成服务挂
#   - hy-smi 缺失 / 执行失败 / 无有效输出：分别报原因
# GPU 快照阈值：HY_MEM_WARN（默认 95，显存使用率 %）、HY_TEMP_WARN（默认 85，结温 °C）。
# 长时间连续采样（每 5s CSV）参考 /public/home/__ACCOUNT__/all/data/hysmi_collect_v1.sh（hy-smi -idmon/-tdmon csv）。

set -uo pipefail

NODES="${NODES:-172.20.2.21 172.20.2.22 172.20.2.23 172.20.2.24 172.20.2.25 172.20.2.26 172.20.2.27 172.20.2.28 172.20.2.29 172.20.2.30}"
ROUTER="${ROUTER:-http://172.20.2.21:30000}"
CONTAINER="${CONTAINER:-glm53-w4a8-pod5}"
MODEL="${MODEL:-/public/ai_data/model/GLM-5.3-Channel-INT4-w4a8}"
PR71_SHA="${PR71_SHA:-fd3efad0302008aeb1fb55444ec1ad9a4301eab3df4d26294fb573fd1c1997ba}"
GRAMMAR_PATH="/usr/local/lib/python3.10/dist-packages/sglang/srt/constrained/grammar_manager.py"
SSH_OPTS="-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=6"
HY_MEM_WARN="${HY_MEM_WARN:-95}"
HY_TEMP_WARN="${HY_TEMP_WARN:-85}"

WATCH=0
INTERVAL=30
case "${1:-}" in
  --watch) WATCH=1; INTERVAL="${2:-30}" ;;
  -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
  '') ;;
  *) echo "unknown arg: $1" >&2; exit 2 ;;
esac

PASS=0; WARN=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  [ OK ] %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$*"; }
warn() { WARN=$((WARN+1)); printf '  [WARN] %s\n' "$*"; }

getv() { # getv "<k=v;k=v>" KEY
  printf '%s\n' "$1" | tr ';' '\n' | sed -n "s/^$2=//p" | head -1
}

node_probe() { # $1 = node ip；一次 ssh 拉回分层状态：SSH→Docker→容器→进程→PR71/日志→IB→hy-smi
  ssh $SSH_OPTS "__SSH_USER__@$1" "CONTAINER='$CONTAINER' GRAMMAR_PATH='$GRAMMAR_PATH' bash -s" 2>/dev/null <<'EOS'
echo "PROBE=ok"
C="$CONTAINER"; G="$GRAMMAR_PATH"

# 1) Docker 可用性
if ! command -v docker >/dev/null 2>&1; then dockerst=no_docker
elif timeout 8 docker info >/dev/null 2>&1; then dockerst=ok
else dockerst=unavailable
fi

run_state=unknown; p=unknown; s=""; d=""; e=""
if [ "$dockerst" = "ok" ]; then
  # 2) 容器存在 / 运行（inspect 退出码 0=存在，1=不存在；124 超时等其他=unknown）
  insp=$(timeout 8 docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null); irc=$?
  if [ $irc -eq 0 ]; then
    if [ "$insp" = "true" ]; then run_state=running; else run_state=stopped; fi
  elif [ $irc -eq 1 ]; then run_state=absent
  else run_state=unknown; fi
  # 3) 服务进程 / PR71 / 日志（仅容器 running 时）
  if [ "$run_state" = "running" ]; then
    p=$(timeout 8 docker exec "$C" sh -c "ps -eo args 2>/dev/null | grep -c '[s]glang.launch_server'" 2>/dev/null | tr -d '\r')
    [ -n "$p" ] || p=unknown
    s=$(timeout 8 docker exec "$C" sha256sum "$G" 2>/dev/null | cut -c1-64 | tr -d '\r')
    d=$(timeout 8 docker exec "$C" sh -c 'ls -dt /tmp/glm53-3p1d/*/ 2>/dev/null | head -1' 2>/dev/null | tr -d '\r')
    if [ -n "$d" ]; then
      e=$(timeout 8 docker exec "$C" sh -c "tail -n 300 ${d}service.log 2>/dev/null | grep -ciE 'Traceback|Exception|CUDA error|OOM|Killed'" 2>/dev/null | tr -d '\r')
    fi
  fi
fi

# 4) IB（宿主机 sysfs）
if [ -d /sys/class/infiniband ]; then
  ib=$(for x in /sys/class/infiniband/*/ports/*; do [ -e "$x/state" ] || continue; printf '%s=%s,' "$(echo "$x" | cut -d/ -f5)" "$(cat "$x/state" 2>/dev/null | tr -d '\n')"; done)
else
  ib=NODIR
fi

# 5) hy-smi 采集：区分 missing / fail / parse_empty / ok
HYBIN=$(command -v hy-smi 2>/dev/null || true)
[ -z "$HYBIN" ] && [ -x /opt/hyhal/bin/hy-smi ] && HYBIN=/opt/hyhal/bin/hy-smi
hy=""; hyst=missing
if [ -n "$HYBIN" ]; then
  hyout=$(timeout 6 "$HYBIN" --showuse --showmemuse --showmeminfo vram --showtemp --showpower 2>/dev/null); hyrc=$?
  if [ $hyrc -ne 0 ] || [ -z "$hyout" ]; then
    hyst=fail
  else
    hy=$(printf '%s\n' "$hyout" | awk '
      /^HCU\[[0-9]+\]/ {
        if (match($0, /HCU\[[0-9]+\]/)) c = substr($0, RSTART+4, RLENGTH-5)
        v = $0; sub(/^.*: /, "", v)
        if ($0 ~ /HCU use \(%\)/) u[c] = v
        else if ($0 ~ /HCU memory use/) m[c] = v
        else if ($0 ~ /vram Total Used Memory/) um[c] = v
        else if ($0 ~ /vram Total Memory/) tm[c] = v
        else if ($0 ~ /Sensor junction/) tj[c] = v
        else if ($0 ~ /Average Graphics Package Power/) pw[c] = v
      }
      END {
        out = ""
        for (c = 0; c < 4; c++) {
          if (c in u) {
            if (out != "") out = out "|"
            out = out c ":u" u[c] ",m" m[c] ",um" um[c] ",tm" tm[c] ",tj" tj[c] ",pw" pw[c]
          }
        }
        print out
      }')
    if [ -n "$hy" ]; then hyst=ok; else hyst=parse_empty; fi
  fi
fi

echo "DOCKER=$dockerst;RUN=$run_state;PROCS=$p;SHA=$s;DIR=$d;ERR=$e;IB=$ib;HY=$hy;HYST=$hyst"
EOS
}

show_gpu() { # $1=node $2=hyst $3=hy 串（c:u..,m..,um..,tm..,tj..,pw.. | ...）
  local n="$1" hyst="$2" hy="$3" line="" hywarn="" cards=0 c rest u m um tm tj pw seg tmp tj_i
  local mem_warn="${HY_MEM_WARN:-95}" temp_warn="${HY_TEMP_WARN:-85}"
  case "$hyst" in
    ok) ;;
    missing)     warn "$n 未找到 hy-smi（GPU 状态未采集）"; return ;;
    fail)        warn "$n hy-smi 执行失败/超时（GPU 状态未采集）"; return ;;
    parse_empty) warn "$n hy-smi 输出无有效数据（GPU 状态未采集）"; return ;;
    *)           warn "$n hy-smi 状态未知（${hyst:-?}，GPU 状态未采集）"; return ;;
  esac
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    c=${seg%%:*}; rest=${seg#*:}
    tmp=$(printf '%s\n' "$rest" | tr ',' '\n')
    u=$(printf '%s\n' "$tmp" | sed -n 's/^u\([0-9.]*\)$/\1/p'); m=$(printf '%s\n' "$tmp" | sed -n 's/^m\([0-9.]*\)$/\1/p')
    um=$(printf '%s\n' "$tmp" | sed -n 's/^um\([0-9.]*\)$/\1/p'); tm=$(printf '%s\n' "$tmp" | sed -n 's/^tm\([0-9.]*\)$/\1/p')
    tj=$(printf '%s\n' "$tmp" | sed -n 's/^tj\([0-9.]*\)$/\1/p'); pw=$(printf '%s\n' "$tmp" | sed -n 's/^pw\([0-9.]*\)$/\1/p')
    [ -n "$c" ] || continue
    cards=$((cards+1))
    line="$line HCU[$c]:u${u:-?}%/mem${m:-?}%(used${um:-?}/${tm:-?}M,tj${tj:-?}C,${pw:-?}W)"
    if [ "${m:-0}" -ge "$mem_warn" ] 2>/dev/null; then hywarn="$hywarn HCU[$c]_mem=${m}%"; fi
    tj_i=${tj%%.*}
    if [ -n "$tj_i" ] && [ "$tj_i" -ge "$temp_warn" ] 2>/dev/null; then hywarn="$hywarn HCU[$c]_tj=${tj}C"; fi
  done <<< "$(printf '%s' "$hy" | tr '|' '\n')"
  if [ "$cards" -eq 0 ]; then
    warn "$n hy-smi 无有效卡数据（GPU 状态未采集）"
  elif [ "$cards" -lt 4 ]; then
    warn "$n GPU 仅上报 $cards/4 张卡：$line"
  elif [ -n "$hywarn" ]; then
    warn "$n GPU 阈值告警：$hywarn |$line"
  else
    ok "$n GPU:$line"
  fi
}

check_all() {
  PASS=0; WARN=0; FAIL=0
  echo "==================== w4a8 3P1D 监控 $(date '+%F %T') ===================="

  echo "[1] 容器 / launch_server / PR71 / 日志 / IB / GPU（$NODES）"
  for n in $NODES; do
    local out node_rc dockerst r p s e ib hy hyst ibbad
    # PROBE 标记表明远端 shell 已执行到探测脚本。区分 SSH 失败与远端探测非零退出。
    out=$(node_probe "$n"); node_rc=$?
    if ! printf '%s\n' "$out" | grep -q '^PROBE=ok'; then
      bad "$n SSH 未建立或远端探测未启动（状态未采集，不代表容器或服务异常）"
      continue
    fi
    ok "$n SSH=ok"
    if [ "$node_rc" -ne 0 ]; then warn "$n 远端探测脚本退出码=$node_rc（以下结果可能不完整）"; fi
    dockerst=$(getv "$out" DOCKER); r=$(getv "$out" RUN); p=$(getv "$out" PROCS)
    s=$(getv "$out" SHA); e=$(getv "$out" ERR); ib=$(getv "$out" IB); hy=$(getv "$out" HY); hyst=$(getv "$out" HYST)

    # 1) Docker → 容器 → 进程/PR71/日志（逐层报，不把探测失败当服务异常）
    if [ "$dockerst" != "ok" ]; then
      case "$dockerst" in
        no_docker)   bad "$n Docker 命令不存在（容器/进程/PR71/日志未采集）" ;;
        unavailable) bad "$n Docker 不可用（docker info 失败：daemon 未启或权限不足；容器/进程/PR71/日志未采集）" ;;
        *)           bad "$n Docker 状态未知（${dockerst:-?}；容器/进程/PR71/日志未采集）" ;;
      esac
    elif [ "$r" = "absent" ]; then
      bad "$n 容器 $CONTAINER 不存在（launch_server/PR71/日志未采集）"
    elif [ "$r" = "stopped" ]; then
      bad "$n 容器未运行（stopped；launch_server/PR71/日志未采集）"
    elif [ "$r" != "running" ]; then
      bad "$n 容器状态查询失败/超时（${r:-unknown}；launch_server/PR71/日志未采集）"
    else
      if [ "${p:-unknown}" = "unknown" ] || [ -z "$p" ]; then
        warn "$n launch_server 进程数未采集到（docker exec 失败）"
      elif [ "$p" -ge 1 ] 2>/dev/null; then
        ok "$n container=Up launch_server=$p"
      else
        bad "$n 容器 Up 但 launch_server=0"
      fi
      if [ "$s" = "$PR71_SHA" ]; then
        ok "$n pr71 sha OK"
      elif [ -z "$s" ]; then
        warn "$n pr71 sha 未采集到（docker exec sha256sum 失败）"
      else
        warn "$n pr71 sha=${s}（期望 ${PR71_SHA:0:12}…）"
      fi
      if [ -z "$d" ]; then
        warn "$n 未找到 /tmp/glm53-3p1d/*/ 日志目录（未起过服务或已清理）"
      elif [ -z "$e" ]; then
        warn "$n service.log error-like 计数未采集到"
      elif [ "$e" -gt 0 ] 2>/dev/null; then
        warn "$n service.log 最近 300 行有 ${e} 条 error-like（Traceback/Exception/OOM…）"
      else
        ok "$n service.log 最近 300 行无 error-like"
      fi
    fi

    # 2) IB
    if [ "$ib" = "NODIR" ]; then
      warn "$n 宿主机无 /sys/class/infiniband（IB 状态未采集）"
    elif [ -n "$ib" ]; then
      ibbad=$(printf '%s\n' "$ib" | tr ',' '\n' | grep -v 'ACTIVE' | grep -v '^$' | tr '\n' ' ' || true)
      if [ -z "$ibbad" ]; then
        ok "$n IB 全 ACTIVE（$(printf '%s\n' "$ib" | tr ',' '\n' | grep -c 'ACTIVE') 口）"
      else
        warn "$n IB 非 ACTIVE：$ibbad"
      fi
    else
      warn "$n 读不到 IB 端口状态（状态未采集）"
    fi

    # 3) GPU 快照
    show_gpu "$n" "$hyst" "$hy"
  done

  echo "[2] Router / Workers / 模型（$ROUTER）"
  local code wj summary
  code=$(curl --noproxy '*' -s -m 5 -o /dev/null -w '%{http_code}' "$ROUTER/health" 2>/dev/null || true)
  if [ "$code" = "200" ]; then ok "router $ROUTER/health = 200"; else bad "router $ROUTER/health = ${code:-000}"; fi

  wj=$(curl --noproxy '*' -s -m 6 "$ROUTER/workers" 2>/dev/null || true)
  summary=""
  if [ -n "$wj" ]; then
    summary=$(printf '%s' "$wj" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    print("SUMMARY parse_error")
    raise SystemExit
ws = d.get("workers", [])
p = [w for w in ws if w.get("worker_type") == "prefill"]
q = [w for w in ws if w.get("worker_type") == "decode"]
h = [w for w in ws if w.get("is_healthy")]
print("SUMMARY total=%d prefill=%d decode=%d healthy=%d" % (len(ws), len(p), len(q), len(h)))
for w in ws:
    print("WORKER %s %s %s" % (w.get("worker_type"), w.get("url"), w.get("is_healthy")))
' 2>/dev/null || true)
  fi
  if printf '%s\n' "$summary" | grep -q '^SUMMARY total=4 prefill=3 decode=1 healthy=4'; then
    ok "workers 3P+1D 全 healthy"
  else
    bad "workers 异常：$(printf '%s\n' "$summary" | grep '^SUMMARY' | sed 's/^SUMMARY //' || echo '无响应')"
  fi
  for u in $(printf '%s\n' "$summary" | awk '/^WORKER /{print $3}'); do
    local c; c=$(curl --noproxy '*' -s -m 4 -o /dev/null -w '%{http_code}' "$u/health" 2>/dev/null || true)
    if [ "$c" = "200" ]; then ok "worker $u health 200"; else bad "worker $u health=${c:-000}"; fi
  done

  local models
  models=$(curl --noproxy '*' -s -m 5 "$ROUTER/v1/models" 2>/dev/null || true)
  if printf '%s' "$models" | grep -q "$MODEL"; then
    ok "/v1/models 含 $MODEL"
  else
    bad "/v1/models 未返回 $MODEL"
  fi

  echo "----- 汇总: PASS=$PASS WARN=$WARN FAIL=$FAIL -----"
  [ "$FAIL" -eq 0 ]
}

if [ "$WATCH" -eq 0 ]; then
  check_all
  exit $?
else
  while true; do
    check_all || true
    sleep "$INTERVAL"
  done
fi
