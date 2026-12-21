#!/bin/bash
# PD 部署通用分发器
# 用法: pd-launch.sh <model> <start|router|stop|status|dryrun>
# 读 models/<model>/node.conf 认本机角色(P/D)，执行对应 p.sh / d.sh
# 脚本不碰模型参数与环境变量，P/D 脚本各自自包含

set -euo pipefail

if [ $# -lt 2 ]; then
    echo "用法: pd-launch.sh <model> <start|router|stop|status|dryrun>"
    echo "  model : models/ 下的模型目录名 (如 glm5)"
    exit 1
fi

MODEL="$1"
ACTION="$2"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODEL_DIR="${SCRIPT_DIR}/models/${MODEL}"

if [ ! -d "${MODEL_DIR}" ]; then
    echo "错误: 模型目录不存在: ${MODEL_DIR}"
    exit 1
fi

cd "${MODEL_DIR}"

# 从 node.conf 解析本机角色及实例信息 (格式: <角色> <实例ID> <IP>)
# 输出: ROLE INSTANCE_ID MASTER_IP RANK NODES (空格分隔)
get_role() {
    local host_ip role inst master rank nodes
    host_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    if [ -z "${host_ip}" ]; then
        host_ip=$(hostname -i 2>/dev/null | awk '{print $1}')
    fi
    role=$(awk -v ip="${host_ip}" '$NF==ip{print $1; exit}' node.conf)
    [ -z "$role" ] && { echo ""; return; }
    inst=$(awk -v ip="${host_ip}" '$NF==ip{print $2; exit}' node.conf)
    master=$(awk -v inst="$inst" -v r="$role" '$1==r && $2==inst{print $3; exit}' node.conf)
    rank=$(awk -v inst="$inst" -v r="$role" '$1==r && $2==inst{print $3}' node.conf | grep -n "$host_ip" | cut -d: -f1)
    rank=$((rank-1))
    nodes=$(awk -v inst="$inst" -v r="$role" '$1==r && $2==inst{c++} END{print c+0}' node.conf)
    echo "$role $inst $master $rank $nodes"
}

case "${ACTION}" in
    start)
        if [ ! -f node.conf ]; then
            echo "错误: ${MODEL_DIR}/node.conf 不存在"
            exit 1
        fi
        PARSED=$(get_role)
        if [ -z "${PARSED}" ]; then
            echo "错误: 本机不在 ${MODEL}/node.conf 中，无法判定角色"
            hostname -I
            exit 1
        fi
        read ROLE INSTANCE_ID MASTER_IP RANK NODES <<< "${PARSED}"
        echo "[pd-launch] model=${MODEL} role=${ROLE} instance=${INSTANCE_ID} rank=${RANK}/${NODES} master=${MASTER_IP} host=$(hostname)"
        case "${ROLE}" in
            P) exec ./p.sh ;;
            D) exec ./d.sh ;;
            *) echo "错误: node.conf 角色必须是 P 或 D，得到: ${ROLE}"; exit 1 ;;
        esac
        ;;
    dryrun)
        # 不真跑 sglang：只认角色、算出实例/rank/master、校验脚本语法、打印将执行的脚本和关键参数
        if [ ! -f node.conf ]; then
            echo "错误: ${MODEL_DIR}/node.conf 不存在"
            exit 1
        fi
        PARSED=$(get_role)
        HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
        echo "[pd-launch] === DRY RUN ==="
        echo "  host=$(hostname) ip=${HOST_IP} model=${MODEL}"
        if [ -z "${PARSED}" ]; then
            echo "  角色: 未在 node.conf 中找到本机，不会执行"
            exit 1
        fi
        read ROLE INSTANCE_ID MASTER_IP RANK NODES <<< "${PARSED}"
        echo "  角色: ${ROLE}"
        echo "  实例ID: ${INSTANCE_ID}"
        echo "  rank: ${RANK} / ${NODES} 节点"
        echo "  master: ${MASTER_IP}"
        case "${ROLE}" in
            P) TARGET=p.sh ;;
            D) TARGET=d.sh ;;
            *) echo "  错误: 未知角色 ${ROLE}"; exit 1 ;;
        esac
        echo "  将执行: ./${TARGET}"
        if [ ! -f "${TARGET}" ]; then
            echo "  错误: ${TARGET} 不存在"
            exit 1
        fi
        bash -n "${TARGET}" && echo "  语法校验: OK" || { echo "  语法校验: FAIL"; exit 1; }
        echo "  脚本关键参数:"
        grep -E "^(PORT|TP|PP|DP|EP|ATTN_CP_SIZE)=" "${TARGET}" | sed "s/^/    /" || true
        echo "[pd-launch] === DRY RUN END (未启动服务) ==="
        ;;
    router)
        if [ ! -f router.sh ]; then
            echo "错误: ${MODEL_DIR}/router.sh 不存在"
            exit 1
        fi
        echo "[pd-launch] model=${MODEL} starting router"
        exec ./router.sh
        ;;
    stop)
        # 杀本机该模型的 p.sh/d.sh 进程（及其拉起的 sglang）
        echo "[pd-launch] model=${MODEL} stopping"
        pkill -f "models/${MODEL}/[pd].sh" 2>/dev/null || true
        pkill -f "launch_server.*model-path.*/${MODEL}" 2>/dev/null || true
        echo "[pd-launch] stopped"
        ;;
    status)
        echo "[pd-launch] model=${MODEL} status on $(hostname):"
        ps -ef | grep -E "models/${MODEL}/[pd]\.sh|launch_server" | grep -v grep || echo "  (无运行进程)"
        echo "--- 端口 ---"
        ss -tlnp 2>/dev/null | grep -E "30000|30001|30005|30006" || echo "  (无相关端口监听)"
        ;;
    *)
        echo "错误: 未知动作 '${ACTION}'，支持: start|router|stop|status|dryrun"
        exit 1
        ;;
esac
