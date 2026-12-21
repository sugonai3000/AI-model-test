#!/usr/bin/env bash
# StereoCrafter · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/StereoCrafter"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/6] 获取代码（含子模块）=="
if [ ! -d "${REPO}/.git" ]; then
  git clone --recursive https://github.com/TencentARC/StereoCrafter.git "${REPO}"
fi
cd "${REPO}"

echo "== [2/6] 系统依赖 + 安装 Python 依赖 =="
apt-get update -qq
apt-get install -y -qq --no-install-recommends ffmpeg build-essential
apt-get clean
sed -E '/^(torch|torchvision|xformers)([<>=!~]|$)/d' requirements.txt > requirements-dcu.txt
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
  -r requirements-dcu.txt \
  -c constraints-dcu.txt \
  imageio imageio-ffmpeg ftfy einops ninja modelscope \
  -i "${PIP_MIRROR}"

echo "== [3/6] 适配并编译 Forward-Warp CUDA 扩展 =="
if [ -f "${REPO}/.zy_forward_warp_built" ]; then
  echo "Forward-Warp 已编译过，跳过"
else
  cd "${REPO}/dependency/Forward-Warp/Forward_Warp/cuda"
  [ -f forward_warp_cuda_kernel.cu.bak ] || cp forward_warp_cuda_kernel.cu forward_warp_cuda_kernel.cu.bak
  [ -f forward_warp.h.bak ] || cp forward_warp.h forward_warp.h.bak
  sed -i \
    -e 's@#include <THC/THCAtomics.cuh>@#include <ATen/cuda/Atomic.cuh>@' \
    -e 's/\.type(),/.scalar_type(),/g' \
    -e 's/\.data</.data_ptr</g' \
    forward_warp_cuda_kernel.cu
  sed -i \
    's/const int CUDA_NUM_THREADS = 1024;/const int CUDA_NUM_THREADS = 256;/' \
    forward_warp.h

  python3 -m pip uninstall -y kernels >/dev/null 2>&1 || true
  python3 -m pip uninstall -y peft >/dev/null 2>&1 || true
  export PYTORCH_ROCM_ARCH="${PYTORCH_ROCM_ARCH:-gfx938}"
  export MAX_JOBS="${MAX_JOBS:-2}"
  cd "${REPO}/dependency/Forward-Warp"
  python3 -m pip install --no-build-isolation --no-deps ./Forward_Warp/cuda
  python3 -m pip install --no-build-isolation --no-deps .
  touch "${REPO}/.zy_forward_warp_built"
fi

echo "== [4/6] 下载权重 =="
cd "${REPO}"
mkdir -p weights

if [ ! -s weights/stable-video-diffusion-img2vid-xt-1-1/vae/diffusion_pytorch_model.fp16.safetensors ]; then
  modelscope download \
    stabilityai/stable-video-diffusion-img2vid-xt-1-1 \
    model_index.json \
    scheduler/scheduler_config.json \
    feature_extractor/preprocessor_config.json \
    image_encoder/config.json \
    image_encoder/model.fp16.safetensors \
    vae/config.json \
    vae/diffusion_pytorch_model.fp16.safetensors \
    --local-dir ./weights/stable-video-diffusion-img2vid-xt-1-1
fi

if [ ! -s weights/DepthCrafter/diffusion_pytorch_model.safetensors ]; then
  modelscope download AI-ModelScope/DepthCrafter \
    config.json \
    diffusion_pytorch_model.safetensors \
    --local-dir ./weights/DepthCrafter
fi

# 注意：下载到 unet_diffusers 子目录，匹配官方代码加载路径
if [ ! -s weights/StereoCrafter/unet_diffusers/diffusion_pytorch_model.safetensors ]; then
  modelscope download TencentARC/StereoCrafter \
    config.json \
    diffusion_pytorch_model.safetensors \
    --local-dir ./weights/StereoCrafter/unet_diffusers
fi

echo "== [5/6] 修改视频写入接口 / 分组参数 / 分辨率补边 =="
cd "${REPO}"

[ -f depth_splatting_inference.py.bak ] || cp depth_splatting_inference.py depth_splatting_inference.py.bak
python3 - <<'PY'
from pathlib import Path

path = Path('depth_splatting_inference.py')
source = path.read_text()

if 'from torchvision.io import write_video' in source:
    source = source.replace(
        'from torchvision.io import write_video',
        '''import imageio.v2 as imageio

def write_video(filename, video_array, fps, video_codec="h264", options=None):
    imageio.mimwrite(
        filename, np.clip(video_array, 0, 255).astype(np.uint8),
        fps=fps, codec="libx264",
        ffmpeg_params=["-crf", str((options or {}).get("crf", "16"))],
    )
'''
    )
source = source.replace('window_size: int = 70', 'window_size: int = 23')
source = source.replace('overlap: int = 25', 'overlap: int = 3')
path.write_text(source)
print('patched depth_splatting_inference.py')
PY

[ -f inpainting_inference.py.bak ] || cp inpainting_inference.py inpainting_inference.py.bak
python3 - <<'PY'
from pathlib import Path

path = Path('inpainting_inference.py')
source = path.read_text()

old = '''    height = height // 128 * 128
    width = width // 128 * 128
    frames = frames[:, :, 0:height, 0:width]'''

new = '''    original_height, original_width = height, width
    height = (height + 127) // 128 * 128
    width = (width + 127) // 128 * 128
    frames = torch.nn.functional.pad(
        frames, (0, width - original_width, 0, height - original_height),
        mode="replicate",
    )'''

if old in source:
    source = source.replace(old, new)
    old2 = '    frames_output = torch.cat(results, dim=0).cpu()'
    new2 = old2 + '''
    frames_left = frames_left[:, :, :original_height, :original_width]
    frames_output = frames_output[:, :, :original_height, :original_width]'''
    assert old2 in source, '未找到 frames_output 拼接行'
    source = source.replace(old2, new2)
    path.write_text(source)
    print('patched inpainting_inference.py')
elif 'original_height, original_width = height, width' in source:
    print('inpainting_inference.py 已打过补丁')
else:
    raise SystemExit('未找到原始裁切代码，请检查是否已经修改/仓库版本是否变化')
PY

echo "== [6/6] 校验 =="
python3 - <<'PY'
import torch
print("torch:", torch.__version__)
print("cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
PY
du -sh weights/* 2>/dev/null || true
echo "OK: StereoCrafter 环境就绪（容器内路径 /workspace/StereoCrafter）"
