#!/bin/bash
# DeepSWE 单次全量运行前置检查 —— 门禁
# 目的：把「会污染下一次运行」的残留状态拦在下发之前。不通过直接 exit 1。
#
# 可覆盖变量：
#   DEEPSWE_ROOT     工作根目录（默认 /public/home/USER/1030/deepswe）
#   DEEPSWE_NTASKS   期望题目数（默认 113，改数据集时必须同步）
#   DEEPSWE_API      模型端点（默认 http://1.2.3.4:9922）
#   DEEPSWE_TASKS    题目目录（默认 $DEEPSWE_ROOT/src/tasks）
set -u
ROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
NTASKS=${DEEPSWE_NTASKS:-113}
API=${DEEPSWE_API:-http://1.2.3.4:9922}
TASKS=${DEEPSWE_TASKS:-$ROOT/src/tasks}
FAIL=0
WARN=0
say() { printf '%-52s %s\n' "$1" "$2"; }
warn() { printf '%-52s %s\n' "$1" "$2"; WARN=1; }

# 1) 残留 pier 容器 —— 必须为 0，否则会串题
N=$(docker ps -a --format '{{.Names}}' | grep -cE '__[a-z0-9]{7}-(main|pier-egress-proxy)-1$')
say "残留 pier 容器" "$N"
[ "$N" -ne 0 ] && FAIL=1

# 2) 残留 pier 网络 —— 必须为 0，docker-compose 项目名会撞
N=$(docker network ls --format '{{.Name}}' | grep -cE '__[a-z0-9]{7}')
say "残留 pier 网络" "$N"
[ "$N" -ne 0 ] && FAIL=1

# 3) 残留 pier 镜像 —— 非致命，可复用，仅报告
N=$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -cE '__[a-z0-9]{7}-(main|pier-egress-proxy):')
say "残留 pier 镜像（可复用，不阻塞）" "$N"

# 4) 磁盘
say "/data 可用" "$(df -h /data 2>/dev/null | awk 'NR==2{print $4}')"
say "/public 可用" "$(df -h /public 2>/dev/null | awk 'NR==2{print $4}')"

# 5) 题目数量 —— 与期望不一致说明 src/tasks 不完整或混入了补跑子集
N=$(ls -d "$TASKS"/*/ 2>/dev/null | wc -l)
say "任务总数（期望 $NTASKS）" "$N"
[ "$N" -ne "$NTASKS" ] && FAIL=1

# 6) 模型端点
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$API/v1/models" 2>/dev/null)
say "模型端点 /v1/models" "HTTP $code"
[ "$code" != "200" ] && warn "  ↑ 端点不通，服务是否已起？" ""

# 7) docker 守护
say "docker info" "$(docker info --format '{{.ServerVersion}} containers={{.Containers}}' 2>&1 | head -1)"

echo
if [ "$FAIL" -ne 0 ]; then
  echo "PREFLIGHT: FAIL —— 先清理残留，再下发。"
  echo "  # 清残留容器"
  echo "  docker ps -a --format '{{.Names}}' | grep -E '__[a-z0-9]{7}-(main|pier-egress-proxy)-1\$' | xargs -r docker rm -f"
  echo "  # 清残留网络"
  echo "  docker network ls --format '{{.Name}}' | grep -E '__[a-z0-9]{7}' | xargs -r docker network rm"
  echo "  # 注意：不要 docker system prune！会删掉同集群其他人的容器"
  exit 1
fi
echo "PREFLIGHT: OK"
[ "$WARN" -eq 1 ] && echo "（有告警项，自行确认是否可继续）"
exit 0
