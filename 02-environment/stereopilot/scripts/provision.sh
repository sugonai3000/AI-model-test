#!/usr/bin/env bash
# StereoPilot · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/StereoPilot"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/6] 获取代码（固定提交）=="
if [ ! -d "${REPO}/.git" ]; then
  git clone https://github.com/KlingAIResearch/StereoPilot.git "${REPO}"
fi
cd "${REPO}"
git checkout -q ec87563542eafda33f667da3215e1f4d8b078f49 || echo "WARN: checkout 固定提交失败，继续使用当前 HEAD"

echo "== [2/6] 系统依赖 ffmpeg / time =="
apt-get update -qq
apt-get install -y -qq --no-install-recommends ffmpeg time
apt-get clean

echo "== [3/6] 过滤并安装依赖（锁 torch/torchvision/flash-attn 版本）=="
sed -E '/^[[:space:]]*(torch|torchvision)[[:space:]<>=!~]/d' requirements.txt > requirements-dcu.txt
python3 - <<'PY'
import importlib.metadata as metadata

with open('constraints-dcu.txt', 'w') as output:
    for name in ['torch', 'torchvision', 'flash-attn']:
        try:
            output.write(f'{name}=={metadata.version(name)}\n')
        except metadata.PackageNotFoundError:
            print('skip not installed:', name)
PY
python3 -m pip install \
  -r requirements-dcu.txt \
  -c constraints-dcu.txt \
  -i "${PIP_MIRROR}"
python3 -m pip install toml modelscope -i "${PIP_MIRROR}"

echo "== [4/6] 下载权重 =="
mkdir -p ckpt
if [ ! -s ckpt/StereoPilot.safetensors ]; then
  modelscope download KwaiVGI/StereoPilot \
    StereoPilot.safetensors \
    --local-dir ./ckpt
fi
if [ -z "$(ls -A ckpt/Wan2.1-T2V-1.3B 2>/dev/null || true)" ]; then
  modelscope download Wan-AI/Wan2.1-T2V-1.3B \
    --local-dir ./ckpt/Wan2.1-T2V-1.3B
fi

echo "== [5/6] 生成 BF16 推理配置 toml/infer_dcu.toml =="
python3 - <<'PY'
import toml

config = toml.load('toml/infer.toml')
config['model']['dtype'] = 'bfloat16'
config['model']['transformer_dtype'] = 'bfloat16'

with open('toml/infer_dcu.toml', 'w') as output:
    toml.dump(config, output)
print('written toml/infer_dcu.toml')
PY

echo "== [6/6] 校验 =="
python3 - <<'PY'
import torch
print("torch:", torch.__version__)
print("cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
PY
cat toml/infer_dcu.toml | head -20
echo "OK: StereoPilot 环境就绪（容器内路径 /workspace/StereoPilot）"
