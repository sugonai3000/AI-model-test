#!/usr/bin/env bash
# SD3 (Stable Diffusion 3 Medium) · DCU 测试环境引导脚本（在已登录的设备上执行）
# 作用：拉取/校验镜像 -> 创建或复用容器（工作目录挂到 /workspace）-> 容器内执行 provision.sh
# 用法：WORK_DIR=<使用者指定的宿主机工作目录> [IMAGE=<镜像名:tag或ID>] [CONTAINER=<容器名>] bash bootstrap.sh
set -euo pipefail

MODEL_NAME="SD3 (Stable Diffusion 3 Medium)"
DEFAULT_IMAGE=""
CONTAINER="${CONTAINER:-zy-sd3}"
IMAGE="${IMAGE:-$DEFAULT_IMAGE}"
WORK_DIR="${WORK_DIR:-}"
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROVISION="${SKILL_DIR}/provision.sh"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "$WORK_DIR" ] || die "必须由使用者指定工作目录：WORK_DIR=/宿主机绝对路径 bash bootstrap.sh（该目录会挂载为容器内 /workspace）"
command -v docker >/dev/null 2>&1 || die "未找到 docker，请在已登录的 DCU 设备上执行本脚本"
[ -f "$PROVISION" ] || die "缺少 ${PROVISION}（请确认整个 scripts 目录完整）"
mkdir -p "$WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"

for node in /dev/kfd /dev/dri; do
  [ -e "$node" ] || echo "WARN: 未发现 ${node}，当前宿主机可能不是 DCU 设备" >&2
done

# ---------- 1) 复用已有容器，否则创建 ----------
if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  echo "[1/3] 复用已有容器: ${CONTAINER}"
  [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER")" = "true" ] || docker start "$CONTAINER" >/dev/null
  MOUNT="$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "$CONTAINER")"
  if [ -n "$MOUNT" ] && [ "$MOUNT" != "$WORK_DIR" ]; then
    die "容器 ${CONTAINER} 的 /workspace 已挂载为 ${MOUNT}，与 WORK_DIR=${WORK_DIR} 不一致。请换 CONTAINER 名（如 CONTAINER=${CONTAINER}-2），或直接用原挂载目录"
  fi
else
  if [ -z "$IMAGE" ]; then
    die "未指定镜像。请用 IMAGE=<镜像名:tag> 重试（可先用 docker inspect -f '{{.Config.Image}}' <已有容器名> 查看设备上已有容器用的镜像）"
  fi
  if docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "[1/3] 本地已有镜像: ${IMAGE}"
  else
    echo "[1/3] 本地无镜像 ${IMAGE}，执行 docker pull ..."
    docker pull "$IMAGE" || die "拉取镜像失败：${IMAGE}。若这是记录里的本地镜像 ID（如 6af00fc63a71），请向使用者确认镜像仓库地址后以 IMAGE=<仓库/镜像:tag> 重试"
  fi
  DEV_ARGS=()
  for node in /dev/kfd /dev/mkfd /dev/dri; do
    [ -e "$node" ] && DEV_ARGS+=("--device=${node}")
  done
  [ -d /opt/hyhal ] && DEV_ARGS+=("-v" "/opt/hyhal:/opt/hyhal")
  echo "[1/3] 创建容器 ${CONTAINER}（${WORK_DIR} -> /workspace，镜像 ${IMAGE}）"
  docker run -d --name "$CONTAINER" \
    --network=host --ipc=host --shm-size=16G \
    "${DEV_ARGS[@]}" \
    -v "${WORK_DIR}:/workspace" \
    --group-add video --cap-add=SYS_PTRACE --security-opt seccomp=unconfined \
    "$IMAGE" /bin/bash -c "sleep infinity" >/dev/null
fi

# ---------- 2) 容器内安装环境 ----------
echo "[2/3] 在容器 ${CONTAINER} 内执行 provision.sh ..."
docker cp "$PROVISION" "${CONTAINER}:/tmp/zy_provision.sh"
docker exec "${CONTAINER}" bash /tmp/zy_provision.sh
if [ -d "$SKILL_DIR/assets" ]; then
  for f in "$SKILL_DIR"/assets/*; do
    [ -f "$f" ] || continue
    docker cp "$f" "${CONTAINER}:/workspace/sd3/$(basename "$f")"
    echo "  已放入容器: /workspace/sd3/$(basename "$f")"
  done
fi

# ---------- 3) 汇总 ----------
echo "[3/3] ${MODEL_NAME} 环境准备完成"
echo "  容器        : ${CONTAINER}"
echo "  宿主机工作目录: ${WORK_DIR}  （容器内 /workspace）"
echo "  进入容器    : docker exec -it ${CONTAINER} bash"
