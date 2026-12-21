#!/bin/bash
# 停服务（pod 保留，config 不动）：杀 8 台 sglang + router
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


for ip in $(awk '$1=="P"||$1=="D"{print $3}' node.conf); do
    p=$(kubectl get pods -n "$NS" -o custom-columns='NAME:.metadata.name,IP:.status.podIP' --no-headers 2>/dev/null | awk -v ip="$ip" '$2==ip{print $1}' | head -1)
    printf '%-14s ' "$ip"
    if [ -z "$p" ]; then
        echo "无 pod"
        continue
    fi
    kubectl exec "$p" -n "$NS" -- bash "$WS/kill_pd.sh" 2>&1 | tail -1
done

echo
printf '8000/19923 探活: '
for ip in $(awk '($1=="P"||$1=="D"){k=$1"_"$2; if(!(k in s)){s[k]=1; print $3}}' node.conf); do
    printf '%s=%s ' "$ip" "$(curl -s -m 4 --noproxy '*' -o /dev/null -w '%{http_code}' http://$ip:8000/get_server_info)"
done
printf 'router=%s\n' "$(curl -s -m 4 --noproxy '*' -o /dev/null -w '%{http_code}' http://${ROUTER}/health)"
