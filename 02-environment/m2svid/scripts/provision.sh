#!/usr/bin/env bash
# M2SVid · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/m2svid"
CKPT="${REPO}/ckpts"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/6] 获取代码（含子模块）=="
if [ ! -d "${REPO}/.git" ]; then
  git clone --recursive https://github.com/google-research/m2svid.git "${REPO}"
fi
cd "${REPO}"
if [ -f .gitmodules ] && [ ! -d third_party/Hi3D-Official/.git ] && [ -z "$(ls -A third_party/Hi3D-Official 2>/dev/null)" ]; then
  git submodule update --init --recursive
fi

echo "== [2/6] 安装系统依赖 ffmpeg =="
apt-get update -qq
apt-get install -y -qq --no-install-recommends ffmpeg
apt-get clean

echo "== [3/6] 安装 Python 依赖 =="
python3 -m pip install -i "${PIP_MIRROR}" \
  pytorch-lightning lightning-utilities torchmetrics ffmpeg-python \
  "kornia==0.6.9" matplotlib imageio imageio-ffmpeg safetensors diffusers einops omegaconf \
  open_clip_torch ftfy modelscope fire mediapy decord

echo "== [4/6] 下载权重 =="
mkdir -p "${CKPT}"

# 权重1：SGM 修复主模型（被测目标本体）
if [ ! -s "${CKPT}/m2svid_weights.pt" ]; then
  curl -L -C - --retry 8 --retry-delay 3 --retry-all-errors \
    -o "${CKPT}/m2svid_weights.pt" \
    https://storage.googleapis.com/gresearch/m2svid/m2svid_weights.pt
fi

# 权重2：CLIP ViT-H-14 图像编码器
if [ ! -s "${CKPT}/open_clip_pytorch_model.bin" ]; then
  modelscope download AI-ModelScope/CLIP-ViT-H-14-laion2B-s32B-b79k \
    open_clip_pytorch_model.bin --local-dir "${CKPT}"
fi

# 权重3：DepthCrafter UNet（推理参数 --unet_path ckpts/depthcrafter）
if [ ! -s "${CKPT}/depthcrafter/diffusion_pytorch_model.safetensors" ]; then
  modelscope download AI-ModelScope/DepthCrafter --local-dir "${CKPT}/depthcrafter"
fi

# 权重4：SVD-XT 的 VAE + 图像编码器（推理参数 --pre_train_path ckpts/svd）
if [ ! -s "${CKPT}/svd/vae/diffusion_pytorch_model.fp16.safetensors" ]; then
  modelscope download AI-ModelScope/stable-video-diffusion-img2vid-xt \
    model_index.json \
    scheduler/scheduler_config.json \
    feature_extractor/preprocessor_config.json \
    vae/config.json \
    vae/diffusion_pytorch_model.fp16.safetensors \
    image_encoder/config.json \
    image_encoder/model.fp16.safetensors \
    --local-dir "${CKPT}/svd"
fi

echo "== [5/6] 应用 DCU 兼容补丁（xformers attention / torchvision.io.write_video）=="
python3 - <<'PY'
from pathlib import Path

# 1) 4 个 YAML：xformers 注意力改为 PyTorch 原生实现
yamls = [
    'configs/m2svid.yaml',
    'configs/m2svid_no_fullatten.yaml',
    'configs/testing/pretrained_m2svid.yaml',
    'configs/testing/pretrained_m2svid_no_fullatten.yaml',
]
for y in yamls:
    p = Path(y)
    if not p.exists():
        print('skip missing', y)
        continue
    s = p.read_text()
    new = s.replace('softmax-xformers', 'softmax').replace('vanilla-xformers', 'vanilla')
    if new != s:
        p.write_text(new)
        print('patched', y)

# 2) inpaint_and_refine.py：dtk 版 torchvision 无 write_video，用 imageio 补同签名实现
p = Path('inpaint_and_refine.py')
s = p.read_text()
if 'DCU compatibility shim: torchvision.io.write_video' not in s:
    anchor = 'import torchvision.io\n'
    assert anchor in s, 'inpaint_and_refine.py 中未找到 import torchvision.io，请检查仓库版本'
    shim = anchor + '''
# --- DCU compatibility shim: torchvision.io.write_video -----------------------
# dtk 版 torchvision 未编入 video 模块，无 write_video / read_video。
# 用 imageio + imageio-ffmpeg 提供等价实现，保持原调用签名不变。
if not hasattr(torchvision.io, "write_video"):
    def _write_video_fallback(path, video_array, fps, options=None):
        import imageio.v2 as _imageio
        crf = str((options or {}).get("crf", "17"))
        _imageio.mimsave(
            path, video_array, fps=int(fps), codec="libx264",
            quality=None, ffmpeg_params=["-crf", crf, "-pix_fmt", "yuv420p"],
        )
    torchvision.io.write_video = _write_video_fallback
'''
    s = s.replace(anchor, shim, 1)
    p.write_text(s)
    print('patched inpaint_and_refine.py')
else:
    print('inpaint_and_refine.py 已打过补丁')
PY

echo "== [6/6] 校验 =="
python3 - <<'PY'
import torch
print("torch:", torch.__version__)
print("cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
PY
du -sh "${CKPT}"/* 2>/dev/null || true
echo "OK: M2SVid 环境就绪（容器内路径 /workspace/m2svid）"
