#!/usr/bin/env bash
# Video-Depth-Anything · 容器内环境安装（幂等，可重复执行）
# 由 bootstrap.sh 通过 docker cp + docker exec 调用，也可在容器内直接 bash /tmp/zy_provision.sh
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/Video-Depth-Anything"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/4] 获取代码 =="
if [ ! -d "${REPO}/.git" ]; then
  git clone https://github.com/DepthAnything/Video-Depth-Anything "${REPO}"
fi
cd "${REPO}"

echo "== [2/4] 安装依赖（过滤 torch 系列，卸载 xformers）=="
# 记录做法：requirements.txt 中 torch 部分注释掉后 --no-deps 安装；这里落成 requirements-dcu.txt，不改原文件
sed -E '/^[[:space:]]*(torch|torchvision|torchaudio|xformers)([[:space:]]|[<>=!~]|$)/d' \
  requirements.txt > requirements-dcu.txt
python3 -m pip install -r requirements-dcu.txt --no-deps -i "${PIP_MIRROR}"
python3 -m pip install "pyparsing>=3.1" cycler kiwisolver --no-deps -i "${PIP_MIRROR}"
# 预装 xformers 0.0.23 为 CUDA 12.1 wheel，DCU 上缺 libcudart.so.12，加速算子不可用且会被误判为可用，必须卸载
python3 -m pip uninstall -y xformers >/dev/null 2>&1 || true

echo "== [3/4] 下载权重（huggingface.co 替换为 hf-mirror.com）=="
if [ -d checkpoints ] && find checkpoints -type f -size +10M 2>/dev/null | grep -q .; then
  echo "checkpoints 下已有权重，跳过下载"
else
  [ -f get_weights.sh.bak ] || cp get_weights.sh get_weights.sh.bak
  sed -i 's/huggingface\.co/hf-mirror.com/g' get_weights.sh
  bash get_weights.sh
fi

echo "== [4/4] 校验 =="
python3 - <<'PY'
import torch
print("torch:", torch.__version__)
print("cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
PY
ls -lh checkpoints 2>/dev/null || true
echo "OK: Video-Depth-Anything 环境就绪（容器内路径 /workspace/Video-Depth-Anything）"
