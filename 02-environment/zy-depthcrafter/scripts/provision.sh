#!/usr/bin/env bash
# DepthCrafter · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/DepthCrafter"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/6] 获取代码（固定提交 + LFS）=="
if [ ! -d "${REPO}/.git" ]; then
  git clone https://github.com/tencent/DepthCrafter.git "${REPO}"
fi
cd "${REPO}"
git checkout -q e5186120a71ecb56b69f9e89654198b4eadfaf60 || echo "WARN: checkout 固定提交失败，继续使用当前 HEAD"

echo "== [2/6] 系统依赖 + 卸载冲突包 =="
apt-get update -qq
apt-get install -y -qq --no-install-recommends ffmpeg time git-lfs
apt-get clean
git lfs install >/dev/null 2>&1 || true
git lfs pull || true
python3 -m pip uninstall -y kernels >/dev/null 2>&1 || true
python3 -m pip uninstall -y peft >/dev/null 2>&1 || true

echo "== [3/6] 安装 Python 依赖（锁定版本）=="
python3 - <<'PY'
import importlib.metadata as metadata

with open('constraints-dcu.txt', 'w') as output:
    for name in ['torch', 'torchvision', 'flash-attn']:
        try:
            output.write(f'{name}=={metadata.version(name)}\n')
        except metadata.PackageNotFoundError:
            print('skip not installed:', name)
    output.write('numpy<2\n')
PY
python3 -m pip install \
  'diffusers==0.35.2' \
  'transformers==4.57.3' \
  'accelerate==1.12.0' \
  'huggingface-hub==0.36.2' \
  'decord==0.6.0' \
  'fire==0.7.1' \
  'matplotlib==3.10.7' \
  'mediapy==1.2.4' \
  safetensors imageio imageio-ffmpeg modelscope \
  -c constraints-dcu.txt \
  -i "${PIP_MIRROR}"

echo "== [4/6] 修改源码（避免训练工具的可选依赖）=="
if grep -q 'from diffusers.training_utils import set_seed' depthcrafter/inference.py; then
  [ -f depthcrafter/inference.py.before_seed_fix ] || cp depthcrafter/inference.py depthcrafter/inference.py.before_seed_fix
  sed -i 's/from diffusers.training_utils import set_seed/from accelerate.utils import set_seed/' depthcrafter/inference.py
  echo "patched depthcrafter/inference.py (set_seed)"
else
  echo "depthcrafter/inference.py 已改过 set_seed"
fi

echo "== [5/6] 下载权重 =="
mkdir -p weights
if [ ! -s weights/DepthCrafter/diffusion_pytorch_model.safetensors ]; then
  modelscope download AI-ModelScope/DepthCrafter \
    config.json \
    diffusion_pytorch_model.safetensors \
    --local-dir ./weights/DepthCrafter
fi
if [ ! -s weights/stable-video-diffusion-img2vid-xt/vae/diffusion_pytorch_model.fp16.safetensors ]; then
  modelscope download AI-ModelScope/stable-video-diffusion-img2vid-xt \
    model_index.json \
    scheduler/scheduler_config.json \
    feature_extractor/preprocessor_config.json \
    image_encoder/config.json \
    image_encoder/model.fp16.safetensors \
    vae/config.json \
    vae/diffusion_pytorch_model.fp16.safetensors \
    --local-dir ./weights/stable-video-diffusion-img2vid-xt
fi

echo "== [6/6] 校验 =="
python3 - <<'PY'
import torch, diffusers, transformers, accelerate
print("torch:", torch.__version__, "cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
print("diffusers:", diffusers.__version__, "transformers:", transformers.__version__, "accelerate:", accelerate.__version__)
PY
ls -lh weights/DepthCrafter weights/stable-video-diffusion-img2vid-xt 2>/dev/null || true
echo "OK: DepthCrafter 环境就绪（容器内路径 /workspace/DepthCrafter）"
