#!/usr/bin/env bash
# 在单台 DCU 节点（root / docker 可用）上创建或复用 DeepEP 测试容器。
# 用法: WORK_DIR=/public/home/<user>/deepep_perf_YYYYMMDD bash deploy_container.sh
# 环境变量:
#   WORK_DIR     (必填) 宿主机工作目录，按原路径挂载进容器（容器内同路径可见）
#   CONTAINER    (可选) 容器名，默认 deepep_<hostname>
#   IMAGE        (可选) 镜像名或 ID；默认报告 v1.0 的镜像名；本地没有则尝试 docker pull
#   EXTRA_MOUNTS (可选) 额外挂载，空格分隔，如 "/public:/public /data:/data"
set -euo pipefail

CONTAINER="${CONTAINER:-deepep_$(hostname)}"
IMAGE="${IMAGE:-1.2.3.4:5000/jenkins/model_test_env/sglang:0.5.18-ubuntu22.04-dtk26041-py3.10-scalex40-20261010-1521-dpskv4}"
WORK_DIR="${WORK_DIR:-}"
EXTRA_MOUNTS="${EXTRA_MOUNTS:-}"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "$WORK_DIR" ] || die "必须指定 WORK_DIR（宿主机工作目录绝对路径，容器内同路径挂载）"
[ -d "$WORK_DIR" ] || die "WORK_DIR 不存在: $WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
command -v docker >/dev/null 2>&1 || die "未找到 docker，请在已登录的 DCU 节点上执行"

for dev in /dev/kfd /dev/mkfd /dev/dri /dev/infiniband; do
  [ -e "$dev" ] || echo "WARN: 宿主机缺少 $dev，容器内 DeepEP（尤其 low-latency）可能初始化失败" >&2
done

if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  echo "[复用] 容器已存在: $CONTAINER"
  [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER")" = "true" ] || docker start "$CONTAINER" >/dev/null
  if ! docker inspect -f '{{range .Mounts}}{{.Destination}}{{"\n"}}{{end}}' "$CONTAINER" | grep -qx "$WORK_DIR"; then
    echo "WARN: 现有容器 $CONTAINER 未挂载 $WORK_DIR；若需使用该目录，请 docker rm -f $CONTAINER 后重跑本脚本" >&2
  fi
  exit 0
fi

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "[拉取] 本地无镜像，尝试 docker pull $IMAGE"
  if ! docker pull "$IMAGE"; then
    echo "本机现有镜像（含可能可用的本地 ID）:" >&2
    docker images --format '  {{.Repository}}:{{.Tag}}  {{.ID}}' | head -n 20 >&2
    die "无法拉取镜像 $IMAGE。请用 IMAGE=<仓库/镜像:tag> 重试；若设备上仅有本地镜像 ID（如 8f56ab3fc649），直接用 IMAGE=8f56ab3fc649"
  fi
fi

MOUNT_ARGS=(-v "$WORK_DIR:$WORK_DIR")
[ -d /opt/hyhal ] && MOUNT_ARGS+=(-v /opt/hyhal:/opt/hyhal:ro)
if [ -n "$EXTRA_MOUNTS" ]; then
  for m in $EXTRA_MOUNTS; do MOUNT_ARGS+=(-v "$m"); done
fi

echo "[创建] $CONTAINER（镜像 $IMAGE，挂载 $WORK_DIR）"
docker run -d --name "$CONTAINER" \
  --shm-size 500g \
  --network=host \
  --ipc=host \
  --privileged \
  --device=/dev/kfd \
  --device=/dev/mkfd \
  --device=/dev/dri \
  --device=/dev/infiniband \
  "${MOUNT_ARGS[@]}" \
  --ulimit memlock=-1 \
  "$IMAGE" \
  sleep infinity >/dev/null
docker inspect -f '  container={{.Name}} status={{.State.Status}} image={{.Config.Image}}' "$CONTAINER"
echo "完成。进入容器: docker exec -it $CONTAINER bash"
