#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
validate_config

while read -r host role instance rdma_ip http_ip; do
    printf '=== %s %s%s ===\n' "$host" "$role" "$instance"
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes "$host" \
        bash -s -- "$ROOT" "$CONTAINER" "$IMAGE" "$IMAGE_TAR" "$PR_OVERLAY" \
        "$PR_TARGET" "$MODEL_MOUNT_SOURCE" <<'REMOTE'
set -euo pipefail
root=$1
container=$2
image=$3
image_tar=$4
patch=$5
target=$6
model_mount=$7

if ! docker image inspect "$image" >/dev/null 2>&1; then
    [[ -n "$image_tar" && -r "$image_tar" ]] || {
        printf '镜像缺失且 IMAGE_TAR 不可读: %s\n' "$image_tar" >&2
        exit 3
    }
    docker load -i "$image_tar"
fi

if docker container inspect "$container" >/dev/null 2>&1; then
    actual=$(docker inspect "$container" --format '{{.Config.Image}}')
    [[ "$actual" == "$image" ]] || {
        printf '同名容器镜像不一致: actual=%s expected=%s\n' "$actual" "$image" >&2
        exit 4
    }
    root_mount=$(docker inspect "$container" --format "{{range .Mounts}}{{if eq .Destination \"$root\"}}{{.Source}}{{end}}{{end}}")
    [[ "$root_mount" == "$root" ]] || {
        printf '容器未把 %s 挂载到相同容器路径；请确认后删除并重建 %s\n' "$root" "$container" >&2
        exit 5
    }
    cmd=$(docker inspect "$container" --format '{{json .Config.Cmd}}')
    [[ "$cmd" == *sleep*infinity* ]] || {
        printf '同名容器不是 sleep-infinity 容器，拒绝启动\n' >&2
        exit 6
    }
    [[ "$(docker inspect "$container" --format '{{.State.Running}}')" == true ]] ||
        docker start "$container" >/dev/null
else
    docker run -d \
        --name "$container" \
        --shm-size=32G \
        --network=host \
        --ipc=host \
        --privileged \
        --device=/dev/kfd \
        --device=/dev/dri \
        --security-opt seccomp=unconfined \
        --security-opt label=disable \
        --cap-add=SYS_PTRACE \
        --ulimit memlock=-1 \
        --ulimit stack=67108864 \
        -v /usr/local/hyhal:/opt/hyhal:ro \
        -v "$model_mount:$model_mount:ro" \
        -v /opt/hpc:/opt/hpc:ro \
        -v "$root:$root" \
        -v "$patch:$target:ro" \
        -w "$root" \
        "$image" \
        sleep infinity >/dev/null
fi

if docker exec "$container" bash -lc "pgrep -f '[s]glang' >/dev/null"; then
    printf '%s 中已有 SGLang 进程，停止后续操作\n' "$container" >&2
    exit 7
fi

final=$(docker exec "$container" sha256sum "$target" | awk '{print $1}')
expected=fd3efad0302008aeb1fb55444ec1ad9a4301eab3df4d26294fb573fd1c1997ba
[[ "$final" == "$expected" ]] || {
    printf 'PR #71 校验失败: %s\n' "$final" >&2
    exit 8
}
docker exec "$container" python3 -m py_compile "$target"
printf '%s image=%s PR71=%s service=none\n' "$container" "$image" "$final"
REMOTE
done < <(node_rows)
