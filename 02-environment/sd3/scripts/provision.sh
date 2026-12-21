#!/usr/bin/env bash
# SD3 (Stable Diffusion 3 Medium) · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/sd3"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/4] 目录与依赖 =="
mkdir -p "${REPO}/models" "${REPO}/outputs"
python3 -m pip install ftfy modelscope -i "${PIP_MIRROR}"

echo "== [2/4] 依赖自检 =="
python3 - <<'PY'
import importlib
need = {
    'torch': 'torch',
    'diffusers': 'diffusers',
    'transformers': 'transformers',
    'accelerate': 'accelerate',
    'safetensors': 'safetensors',
    'sentencepiece': 'sentencepiece',
    'google.protobuf': 'google.protobuf',
    'ftfy': 'ftfy',
    'PIL': 'pillow',
}
bad = []
for mod, pkg in need.items():
    try:
        m = importlib.import_module(mod)
        print(f"{mod:16s} {getattr(m, '__version__', 'ok')}")
    except Exception as exc:
        bad.append((mod, pkg, repr(exc)))
        print(f"{mod:16s} MISSING ({exc})")
if bad:
    print("\n以下模块缺失，请先补齐再下载/推理：", ", ".join(p for _, p, _ in bad))
    raise SystemExit(1)
PY

echo "== [3/4] 下载权重（ModelScope）=="
if [ ! -f "${REPO}/models/sd3-medium/model_index.json" ]; then
  modelscope download --model AI-ModelScope/stable-diffusion-3-medium-diffusers \
    --local-dir "${REPO}/models/sd3-medium"
else
  echo "sd3-medium 权重已存在，跳过下载"
fi

echo "== [4/4] 校验 =="
python3 - <<'PY'
import torch, diffusers, transformers
print("torch:", torch.__version__, "cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
print("diffusers:", diffusers.__version__, "transformers:", transformers.__version__)
PY
du -sh "${REPO}/models/sd3-medium" 2>/dev/null || true
echo "OK: SD3 环境就绪（容器内路径 /workspace/sd3）"
