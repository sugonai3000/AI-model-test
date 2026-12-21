#!/bin/bash
# POD4 GLM-5.3 2P1D 一键拉起
#   bash up.sh                 前缀缓存【开】（默认）
#   bash up.sh --nopc          前缀缓存【关】（--disable-radix-cache）
#   bash up.sh --dry-run       只看 8 个 pod 是否 Ready，不做任何改动
#   其它：--skip-precheck 跳过预检；--force 已在跑时先停再起
set -o pipefail
cd "$(dirname "$0")" || exit 1
. ./config.env
export LOG_DIR          # 固定本次的日志目录（带时间戳），launch_all.sh / route.sh 沿用同一个
NS=${NS:-daihw01fc0eccad}

# kubectl 兜底：节点上没有 kubectl 时用共享 home 里的那份（~/bin/kubectl）
command -v kubectl >/dev/null 2>&1 || export PATH="$HOME/bin:$PATH"
if ! command -v kubectl >/dev/null 2>&1; then
    echo "[FAIL] 找不到 kubectl。请在跳板机 ai01 上执行，或先做一次："
    echo "       mkdir -p ~/bin && cp /usr/bin/kubectl ~/bin/ && chmod 755 ~/bin/kubectl"
    exit 1
fi
if ! kubectl get pods -n "$NS" -o name >/dev/null 2>&1; then
    echo "[FAIL] kubectl 连不上集群或没有 $NS 的权限："
    kubectl get pods -n "$NS" 2>&1 | head -3
    exit 1
fi

WAIT_POD=${WAIT_POD:-3600}      # 等 pod Ready
WAIT_READY=${WAIT_READY:-2700}  # 等权重加载完成

MODE=pc; SKIP_PC=0; FORCE=0; DRY=0; THINK=0
for a in "$@"; do
    case "$a" in
        --nopc) MODE=nopc ;;
        --pc)   MODE=pc ;;
        --think) THINK=1 ;;
        --skip-precheck) SKIP_PC=1 ;;
        --force) FORCE=1 ;;
        --dry-run) DRY=1 ;;
        *) echo "未知参数: $a"; echo "用法: bash up.sh [--nopc] [--think] [--skip-precheck] [--force] [--dry-run]"; exit 2 ;;
    esac
done

say() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
# 固定三列，不受 STATUS 里 "7 (2m ago)" 这种带空格的内容影响
podinfo()  { kubectl get pods -n "$NS" -o custom-columns='NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IP:.status.podIP' --no-headers 2>/dev/null; }
pod_of()   { podinfo | awk -v ip="$1" '$3==ip{print $1; exit}'; }
ready_of() { podinfo | awk -v ip="$1" '$3==ip{print $2; exit}'; }
code_of()  { curl -s -m 6 --noproxy '*' -o /dev/null -w '%{http_code}' "http://$1:8000/get_server_info" 2>/dev/null; }

IPS=$(awk '$1=="P"||$1=="D"{print $3}' node.conf)
RANK0=$(awk '($1=="P"||$1=="D"){k=$1"_"$2; if(!(k in seen)){seen[k]=1; print $3}}' node.conf)
D0=$(awk '$1=="D"{print $3; exit}' node.conf)

# ---------- dry-run：只看状态 ----------
if [ "$DRY" = "1" ]; then
    say "dry-run：8 个 pod 状态（不改任何东西）"
    printf '  %-14s %-7s %-6s %s\n' IP READY 角色 POD
    bad=0
    for ip in $IPS; do
        role=$(awk -v ip="$ip" '($1=="P"||$1=="D") && $3==ip{print $1$2}' node.conf)
        rd=$(ready_of "$ip"); pd=$(pod_of "$ip")
        [ "$rd" = "true" ] || bad=$((bad + 1))
        printf '  %-14s %-7s %-6s %s\n' "$ip" "${rd:-<无pod>}" "$role" "${pd:-—}"
    done
    echo
    [ "$bad" -eq 0 ] && echo "  结论：8/8 Ready，可以 bash up.sh" || echo "  结论：$bad 台未 Ready（<无pod>=该节点没建 pod，false=容器还在创建/未就绪）"
    echo "  本次日志目录（--dry-run 不创建）：$LOG_DIR"
    exit 0
fi

# ---------- 已在运行则先停（或提示）：必须在改脚本之前判断 ----------
running=0
for ip in $RANK0; do
    [ "$(code_of "$ip")" = "200" ] && running=$((running + 1))
done
if [ "$running" -gt 0 ]; then
    if [ "$FORCE" = "1" ]; then
        echo "检测到 $running 个实例在跑，--force 先停…"
        bash down.sh >/dev/null 2>&1
        sleep 10
    else
        echo "[STOP] 已有 $running 个实例在跑。要换模式/重启先 bash down.sh，或加 --force"
        exit 1
    fi
fi

# ---------- 缓存模式：改写 p.sh / d.sh 的 RADIX_ARGS ----------
if [ "$MODE" = "nopc" ]; then RADIX='--disable-radix-cache'; else RADIX=''; fi
for f in p.sh d.sh models/glm5/p.sh models/glm5/d.sh; do
    [ -f "$f" ] && sed -i "s|^RADIX_ARGS=.*|RADIX_ARGS=\"$RADIX\"|" "$f"
done

# ---------- 思维链：默认关，--think 打开 ----------
if [ "$THINK" = "1" ]; then TOFF=0; else TOFF=1; fi
for f in p.sh d.sh models/glm5/p.sh models/glm5/d.sh; do
    [ -f "$f" ] && sed -i "s|^THINK_OFF=.*|THINK_OFF=$TOFF|" "$f"
done
if [ ! -f chat_template_nothink.jinja ]; then
    echo "[FAIL] 缺 chat_template_nothink.jinja，先跑一次 bash fix_think.sh"
    exit 1
fi

say "前缀缓存：$( [ "$MODE" = nopc ] && echo '关（--disable-radix-cache）' || echo '开' )"
say "思维链：$( [ "$THINK" = 1 ] && echo '开（--think，会先思考再答）' || echo '关（<|assistant|><think></think> 直接作答）' )"

say "0/5 等 8 个 pod Ready（本次日志：$LOG_DIR）"
deadline=$((SECONDS + WAIT_POD))
while :; do
    pend=""
    for ip in $IPS; do
        rd=$(ready_of "$ip")
        [ "$rd" = "true" ] || pend="$pend $ip(${rd:-无pod})"
    done
    if [ -z "$pend" ]; then echo "  8/8 Ready"; break; fi
    if [ $SECONDS -ge $deadline ]; then
        echo "  [FAIL] 超时，仍未就绪：$pend"
        echo "         首次拉 42G 镜像约 1 小时；看：kubectl get pods -n $NS -o wide | grep glm53"
        exit 1
    fi
    printf '  %s 未就绪：%s  —— 60s 后再看\n' "$(date +%H:%M:%S)" "$pend"
    sleep 60
done

if [ "$SKIP_PC" = "0" ]; then
    say "1/5 预检（要看到 [READY]）"
    bash precheck.sh || { echo "  [FAIL] 预检未通过"; exit 1; }
else
    say "1/5 预检（已跳过）"
fi

say "2/5 下发 8 台 P/D"
bash launch_all.sh --skip-precheck || { echo "  [FAIL] 下发失败"; exit 1; }

say "3/5 等权重加载（3 个 rank0 的 8000 全 200）"
deadline=$((SECONDS + WAIT_READY))
while :; do
    ok=0; total=0; bad=""
    for ip in $RANK0; do
        total=$((total + 1))
        if [ "$(code_of "$ip")" = "200" ]; then ok=$((ok + 1)); else bad="$bad $ip"; fi
    done
    [ "$ok" -eq "$total" ] && { echo "  $ok/$total 已就绪"; break; }
    if [ $SECONDS -ge $deadline ]; then
        echo "  [FAIL] 超时：$ok/$total，未就绪：$bad。看 $LOG_DIR/start_<ip>.log"
        exit 1
    fi
    printf '  %s 就绪 %s/%s（未就绪：%s），60s 后再看…\n' "$(date +%H:%M:%S)" "$ok" "$total" "$bad"
    sleep 60
done

say "4/5 起 router（D rank0 $D0）"
P=$(pod_of "$D0")
[ -z "$P" ] && { echo "  [FAIL] 找不到 $D0 的 pod"; exit 1; }
RLOG="$LOG_DIR/router_$(date +%m%d_%H%M%S).out"
kubectl exec "$P" -n "$NS" -- bash -c \
    "cd $WS && pkill -f '[s]glang_router|[s]glang::router' >/dev/null 2>&1; sleep 1; setsid nohup env LOGDIR=$LOG_DIR bash route.sh >$RLOG 2>&1 </dev/null &" >/dev/null 2>&1
sleep 15
H=$(curl -s -m 8 --noproxy '*' -o /dev/null -w '%{http_code}' "http://${ROUTER}/health")
echo "  http://${ROUTER}/health → $H"
[ "$H" = "200" ] || { echo "  [FAIL] router 没起来，看 $RLOG 和 $LOG_DIR/log_route_*.log"; exit 1; }

say "5/5 校验缓存 / 思维链状态"
for ip in $(awk '$1=="P"{k=$2; if(!(k in s)){s[k]=1; print $3}}' node.conf); do
    printf '  %-14s ' "$ip"
    curl -s -m 8 --noproxy '*' "http://$ip:8000/get_server_info" 2>/dev/null | python3 -c '
import sys, json
try:
    a = json.load(sys.stdin); a = a.get("server_args", a)
    print("disable_radix_cache =", a.get("disable_radix_cache"),
          "| think =", a.get("default_chat_template_kwargs"))
except Exception:
    print("读取失败")
'
done

echo "  日志目录：$LOG_DIR"
say "验证"
bash verify.sh
