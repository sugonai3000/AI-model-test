#!/usr/bin/env bash
set -eo pipefail
docker run -it \
    --shm-size 200g \
    --network=host \
    --name kimi26 \
    --privileged \
    --device=/dev/kfd \
    --device=/dev/dri \
    --device=/dev/mkfd \
    --group-add video \
    --cap-add=SYS_PTRACE \
    --security-opt seccomp=unconfined \
    -u __CONTAINER_USER__ \
    -v /opt/hyhal/:/opt/hyhal/:ro \
    -v /path/your_code_data/:/path/your_code_data/ \
    -v /data:/data \
    -w /work/kimi2.6 \
    -v /data/home/__ACCOUNT__/sugon/kimi2.6:/work/kimi2.6 \
    harbor.sourcefind.cn:5443/dcu/__REGISTRY_USER__/base/custom:sglang0.5.10rc0-ubuntu22.04-dtk26.04-py3.10-20260428 bash
