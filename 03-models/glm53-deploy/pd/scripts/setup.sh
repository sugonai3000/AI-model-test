#!/bin/bash
# ============================================================
#  GLM-5.3 PD 分离：一键铺开工作区
#  在集群任意节点/跳板机的共享目录里执行，产出可直接跑的 $WS
#  只依赖 bash 4+ / sed / awk，不需要 python
# ============================================================
SK=$(cd "$(dirname "$0")/.." && pwd)
SRC=$SK/scripts
TPL=$SRC/tpl
AST=$SK/assets

WS=""; PSPEC=(); DSPEC=(); ROUTER=""; MODEL=""; NS="daihw01fc0eccad"
PORT=19923; RUNTIME=k8s; PTP=8; DTP=16; CARDS=4; FORCE=0

usage() {
cat <<'U'
用法：
  bash setup.sh --ws <工作区绝对路径> \
                --p <IP,IP> [--p <IP,IP> ...] \
                --d <IP[,IP...]> [--d ...] \
               [--router IP:PORT] [--model 权重路径] [--ns k8s命名空间]
               [--p-tp 8] [--d-tp 16] [--cards 4] [--port 19923]
               [--docker] [--force]

  --p     每个 --p 是一个 prefill 实例，值是它包含的节点（逗号分隔，第一个为 rank0）
  --d     同上，decode 实例
  --p-tp  prefill 的 --tp-size（p.sh 里写死 8 = 2节点×4卡）
  --d-tp  decode 的 tp/dp/ep（d.sh 里写死 16 = 4节点×4卡）
  --cards 每节点卡数，默认 4，只用于算规模告警
  --force 工作区已存在时覆盖

例（POD4：2P1D，8 台 32 卡）：
  bash setup.sh --ws /public/home/__ACCOUNT__/glm53_pd_ws \
    --p 172.20.2.64,172.20.2.66 \
    --p 172.20.2.68,172.20.2.69 \
    --d 172.20.2.61,172.20.2.62,172.20.2.65,172.20.2.70
U
}

while [ $# -gt 0 ]; do
    case "$1" in
        --ws)      WS=$2; shift 2 ;;
        --p)       PSPEC+=("$2"); shift 2 ;;
        --d)       DSPEC+=("$2"); shift 2 ;;
        --router)  ROUTER=$2; shift 2 ;;
        --model)   MODEL=$2; shift 2 ;;
        --ns)      NS=$2; shift 2 ;;
        --port)    PORT=$2; shift 2 ;;
        --p-tp)    PTP=$2; shift 2 ;;
        --d-tp)    DTP=$2; shift 2 ;;
        --cards)   CARDS=$2; shift 2 ;;
        --docker)  RUNTIME=docker; shift ;;
        --force)   FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1"; usage; exit 2 ;;
    esac
done

[ -z "$WS" ] && { echo "[FAIL] 缺少 --ws"; usage; exit 2; }
[ ${#PSPEC[@]} -eq 0 ] && { echo "[FAIL] 至少给一个 --p"; exit 2; }
[ ${#DSPEC[@]} -eq 0 ] && { echo "[FAIL] 至少给一个 --d"; exit 2; }

# ---------- 校验 IP ----------
is_ip() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do [ "$o" -le 255 ] || return 1; done
}
ALL=()
for spec in "${PSPEC[@]}" "${DSPEC[@]}"; do
    IFS=, read -ra _a <<< "$spec"
    for ip in "${_a[@]}"; do
        is_ip "$ip" || { echo "[FAIL] 非法 IP: '$ip'（来自 $spec）"; exit 2; }
        ALL+=("$ip")
    done
done
DUP=$(printf '%s\n' "${ALL[@]}" | sort | uniq -d)
[ -n "$DUP" ] && { echo "[FAIL] IP 重复: $DUP"; exit 2; }

P_RANK0=(); D_RANK0=()
for spec in "${PSPEC[@]}"; do P_RANK0+=("${spec%%,*}"); done
for spec in "${DSPEC[@]}"; do D_RANK0+=("${spec%%,*}"); done

[ -z "$MODEL" ] && MODEL=/public/ai_data/model/GLM-5.3-Channel-FP8-w8a8-1015
[ -z "$ROUTER" ] && ROUTER="${D_RANK0[0]}:$PORT"
MODELHOST=$(dirname "$MODEL")

# ---------- 规模校验（只告警，不拦）----------
chk() {   # $1=spec $2=期望卡数 $3=角色 $4=改哪里
    IFS=, read -ra _a <<< "$1"
    local c=$(( ${#_a[@]} * CARDS ))
    [ "$c" = "$2" ] || echo "  [WARN] $3 实例 [$1] = ${#_a[@]}节点×${CARDS}卡 = ${c} 卡，与 $4=$2 不符 —— 要改 $4，否则起不来"
}
for s in "${PSPEC[@]}"; do chk "$s" "$PTP" "P" "p.sh 的 --tp-size"; done
for s in "${DSPEC[@]}"; do chk "$s" "$DTP" "D" "d.sh 的 tp/dp/ep"; done

# ---------- 落地 ----------
if [ -f "$WS/up.sh" ] && [ "$FORCE" != "1" ]; then
    echo "[STOP] $WS 下已有 up.sh（铺过了）。加 --force 覆盖，或换一个 --ws"
    exit 1
fi
mkdir -p "$WS/models/glm5" "$WS/logs" || { echo "[FAIL] 目录不可写: $WS"; exit 1; }

echo "--- 1/7 拷执行脚本"
for f in up.sh down.sh status.sh probe.sh lib.sh precheck.sh launch_all.sh \
         pd-launch.sh verify.sh kill_pd.sh check_image.sh fix_think.sh thk_patch.py; do
    cp -f "$SRC/$f" "$WS/$f"
done

echo "--- 2/7 拷 serve 脚本（p.sh / d.sh 各两份：根 + models/glm5）"
cp -f "$TPL/p.sh" "$WS/p.sh"
cp -f "$TPL/d.sh" "$WS/d.sh"
cp -f "$TPL/p.sh" "$WS/models/glm5/p.sh"
cp -f "$TPL/d.sh" "$WS/models/glm5/d.sh"

echo "--- 3/7 生成 node.conf（$(( ${#PSPEC[@]} + ${#DSPEC[@]} )) 个实例 / ${#ALL[@]} 节点）"
{
    echo "# GLM-5.3 拓扑 —— setup.sh 于 $(date '+%F %T') 生成"
    echo "# 格式：<P|D> <实例号> <IP>；同一实例第一行 = rank0(master)"
    echo "# 改拓扑请重跑 setup.sh：p.sh/d.sh 靠这个文件判角色、算 rank/nnodes"
    i=0
    for spec in "${PSPEC[@]}"; do
        i=$((i+1)); IFS=, read -ra _a <<< "$spec"
        for ip in "${_a[@]}"; do echo "P $i $ip"; done
    done
    i=0
    for spec in "${DSPEC[@]}"; do
        i=$((i+1)); IFS=, read -ra _a <<< "$spec"
        for ip in "${_a[@]}"; do echo "D $i $ip"; done
    done
} > "$WS/node.conf"
cp -f "$WS/node.conf" "$WS/models/glm5/node.conf"

echo "--- 4/7 生成 config.env"
NOPROXY="127.0.0.1,localhost,$(IFS=,; echo "${ALL[*]}")"
sed -e "s#__WS__#$WS#g" -e "s#__NS__#$NS#g" -e "s#__ROUTER__#$ROUTER#g" \
    -e "s#__RUNTIME__#$RUNTIME#g" -e "s#__MODELHOST__#$MODELHOST#g" \
    -e "s#__MODELPATH__#$MODEL#g" "$TPL/config.env" > "$WS/config.env"

echo "--- 5/7 生成 route.sh（按 node.conf 填 --prefill/--decode 与 NO_PROXY）"
{
while IFS= read -r line; do
    if [ "$line" = "__BACKENDS__" ]; then
        echo "python -m sglang_router.launch_router \\"
        echo "  --pd-disaggregation \\"
        for ip in "${P_RANK0[@]}"; do echo "  --prefill http://$ip:8000 \\"; done
        for ip in "${D_RANK0[@]}"; do echo "  --decode http://$ip:8000 \\"; done
    else
        line=${line//__NOPROXY__/$NOPROXY}
        line=${line//__MODEL__/$MODEL}
        line=${line//__PORT__/$PORT}
        echo "$line"
    fi
done < "$TPL/route.sh"
} > "$WS/route.sh"
cp -f "$WS/route.sh" "$WS/models/glm5/router.sh"

echo "--- 6/7 拷资产（模板 / DeepEP / 拓扑配置）"
cp -f "$AST/chat_template_nothink.jinja" "$WS/"
cp -f "$AST/deepep_cfg40.json" "$WS/"
cp -f "$AST/topo.config" "$WS/"
cp -f "$AST/deepep_cfg40.json" "$WS/models/glm5/"
cp -f "$AST/topo.config" "$WS/models/glm5/"

# 思维链模板路径指到本工作区（原文件写死的是 POD4 的路径）
for f in p.sh d.sh models/glm5/p.sh models/glm5/d.sh; do
    sed -i "s#^THINK_TPL=.*#THINK_TPL=\${THINK_TPL:-$WS/chat_template_nothink.jinja}#" "$WS/$f"
done

# 规模与 tp 不符时，按参数改掉
if [ "$PTP" != "8" ]; then
    sed -i "s#--tp-size 8#--tp-size $PTP#" "$WS/p.sh" "$WS/models/glm5/p.sh"
    echo "  p.sh --tp-size -> $PTP"
fi
if [ "$DTP" != "16" ]; then
    for f in "$WS/d.sh" "$WS/models/glm5/d.sh"; do
        sed -i -e "s#^tp=16#tp=$DTP#" -e "s#^dp=16#dp=$DTP#" -e "s#^ep=16#ep=$DTP#" "$f"
    done
    echo "  d.sh tp/dp/ep -> $DTP"
fi

echo "--- 7/7 权限 / 换行 / 语法检查"
find "$WS" -maxdepth 2 -type f \( -name '*.sh' -o -name '*.py' -o -name '*.jinja' -o -name '*.conf' -o -name '*.env' \) -print0 \
    | xargs -0 -r sed -i 's/\r$//'
chmod 755 "$WS"/*.sh "$WS"/models/glm5/*.sh 2>/dev/null
chmod 644 "$WS"/*.jinja "$WS"/*.json "$WS"/*.config "$WS"/*.env 2>/dev/null

bad=0
for f in "$WS"/*.sh "$WS"/models/glm5/*.sh; do
    bash -n "$f" 2>/dev/null || { echo "  [FAIL] 语法错误: $f"; bad=1; }
done
[ "$bad" = "1" ] && { echo "[FAIL] 修好上面再继续"; exit 3; }
[ -f "$WS/chat_template_nothink.jinja" ] || { echo "[FAIL] 缺 chat_template_nothink.jinja"; exit 3; }

cat <<EOT

========== 工作区已就绪 ==========
工作区    : $WS
拓扑      : P ${#PSPEC[@]} 实例 / D ${#DSPEC[@]} 实例，共 ${#ALL[@]} 节点
P rank0   : ${P_RANK0[*]}
D rank0   : ${D_RANK0[*]}
入口      : http://$ROUTER   （model glm5.3-fp8）
权重      : $MODEL
运行时    : $RUNTIME
日志      : $WS/logs/launch_<MMDD_HHMMSS>

下一步（在能访问集群的机器上，有 kubectl 或 docker）：
  cd $WS
  bash up.sh --dry-run     # 只看 ${#ALL[@]} 个 pod 是否 Ready，不动任何东西
  bash up.sh               # 拉起：缓存开 + 思维链关
  bash up.sh --nopc        # 同上但关前缀缓存
  bash up.sh --think       # 同上但开思维链
  bash status.sh           # 进程/显存/端口/router 一屏
  bash down.sh             # 停服务（pod/容器保留）

首次拉 42G 镜像约 1 小时；镜像已在节点上后重起 10~20 分钟。
EOT
