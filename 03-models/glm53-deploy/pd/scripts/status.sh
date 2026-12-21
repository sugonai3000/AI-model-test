#!/bin/bash
# 一眼看状态：pod / 进程 / 显存 / 端口 / router 注册
cd "$(dirname "$0")" || exit 1
. ./config.env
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


if grep -q '^RADIX_ARGS="--disable-radix-cache"' p.sh 2>/dev/null; then
    echo "缓存模式: 关（--disable-radix-cache）"
else
    echo "缓存模式: 开"
fi
echo

printf '%-14s %-6s %-6s %-6s %-6s %-20s %s\n' IP 角色 进程 8000 5123 显存 POD
for ip in $(awk '$1=="P"||$1=="D"{print $1" "$2" "$3}' node.conf | sort -k1,1 -k2,2n | awk '{print $3}'); do
    role=$(awk -v ip="$ip" '($1=="P"||$1=="D") && $3==ip{print $1$2}' node.conf)
    p=$(kubectl get pods -n "$NS" -o custom-columns='NAME:.metadata.name,IP:.status.podIP' --no-headers 2>/dev/null | awk -v ip="$ip" '$2==ip{print $1}' | head -1)
    if [ -z "$p" ]; then
        printf '%-14s %-6s %-6s %-6s %-6s %-20s %s\n' "$ip" "$role" - - - - "无 pod"
        continue
    fi
    st=$(kubectl get pod "$p" -n "$NS" -o custom-columns='PHASE:.status.phase,READY:.status.containerStatuses[0].ready' --no-headers 2>/dev/null | awk '{print $1"/"$2}')
    read -r proc port5123 vram <<<"$(kubectl exec "$p" -n "$NS" -- bash "$WS/probe.sh" 2>/dev/null)"
    code=$(curl -s -m 4 --noproxy '*' -o /dev/null -w '%{http_code}' "http://$ip:8000/get_server_info" 2>/dev/null)
    printf '%-14s %-6s %-6s %-6s %-6s %-20s %s\n' "$ip" "$role" "${proc:-0}" "$code" "${port5123:-?}" "${vram:-n/a}" "${p:0:28}"
    case "$st" in Running/true) ;; *) printf '   └ pod 状态: %s\n' "${st:-未知}";; esac
done

echo
printf 'router http://%s → ' "$ROUTER"
curl -s -m 6 --noproxy '*' "http://${ROUTER}/workers" 2>/dev/null | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    print("无响应"); raise SystemExit
print(d.get("stats"))
for w in d.get("workers", []):
    print("  ", w["worker_type"], w["url"], "healthy=" + str(w["is_healthy"]))
' 2>/dev/null || echo "无响应"
