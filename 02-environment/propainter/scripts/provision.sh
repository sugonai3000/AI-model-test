#!/usr/bin/env bash
# ProPainter · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/ProPainter"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/5] 获取代码 =="
if [ ! -d "${REPO}/.git" ]; then
  git clone https://github.com/sczhou/ProPainter.git "${REPO}"
fi
cd "${REPO}"

echo "== [2/5] 系统依赖（opencv 需要 libGL）=="
apt-get update -qq
apt-get install -y -qq --no-install-recommends libgl1 libglib2.0-0 ffmpeg
apt-get clean

echo "== [3/5] 安装 Python 依赖（过滤 requirements 中的 torch 行）=="
sed -E '/^[[:space:]]*(torch|torchvision|torchaudio|xformers)([[:space:]]|[<>=!~]|$)/d' \
  requirements.txt > requirements-dcu.txt
python3 -m pip install -r requirements-dcu.txt -i "${PIP_MIRROR}"
python3 -m pip install modelscope -i "${PIP_MIRROR}"

echo "== [4/5] 下载权重 =="
mkdir -p weights
if [ ! -s weights/ProPainter.pth ] || [ ! -s weights/recurrent_flow_completion.pth ] || [ ! -s weights/raft-things.pth ]; then
  modelscope download Fluchw/propainter \
    ProPainter.pth \
    recurrent_flow_completion.pth \
    raft-things.pth \
    --local-dir weights
fi

echo "== [5/5] 校验 =="
python3 - <<'PY'
import torch
print("torch:", torch.__version__)
print("cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
PY
ls -lh weights
echo "OK: ProPainter 环境就绪（容器内路径 /workspace/ProPainter）"
