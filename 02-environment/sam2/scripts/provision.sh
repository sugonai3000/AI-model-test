#!/usr/bin/env bash
# SAM2 · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/5] 定位 / 获取仓库 =="
# 兼容两种已有布局：/workspace/sam2（仓库根）或 /workspace/sam2/sam2（device 上旧布局）
if [ -f "${WORK}/sam2/setup.py" ]; then
  REPO="${WORK}/sam2"
elif [ -f "${WORK}/sam2/sam2/setup.py" ]; then
  REPO="${WORK}/sam2/sam2"
else
  git clone https://github.com/facebookresearch/sam2.git "${WORK}/sam2"
  REPO="${WORK}/sam2"
fi
echo "repo = ${REPO}"
cd "${REPO}"

echo "== [2/5] 安装 Python 依赖 =="
python3 -m pip install hydra-core iopath imageio-ffmpeg modelscope -i "${PIP_MIRROR}"
SAM2_BUILD_CUDA=0 python3 -m pip install -e . --no-deps --no-build-isolation

echo "== [3/5] 编译扩展 =="
if find "${REPO}/sam2" -maxdepth 2 -name '_C*.so' 2>/dev/null | grep -q .; then
  echo "sam2 扩展已编译，跳过"
else
  SAM2_BUILD_CUDA=1 SAM2_BUILD_ALLOW_ERRORS=0 python3 setup.py build_ext --inplace
fi

echo "== [4/5] 下载权重 =="
mkdir -p checkpoints
if [ ! -s checkpoints/sam2.1_hiera_large.pt ]; then
  curl -L -C - --retry 3 --retry-delay 5 \
    -o checkpoints/sam2.1_hiera_large.pt \
    https://dl.fbaipublicfiles.com/segment_anything_2/092824/sam2.1_hiera_large.pt \
    -w '\nHTTP=%{http_code} size=%{size_download} speed=%{speed_download}B/s time=%{time_total}s\n'
fi

echo "== [5/5] 校验 =="
python3 - <<'PY'
import torch
print("torch:", torch.__version__)
print("cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
try:
    import sam2
    print("sam2 import ok:", getattr(sam2, "__version__", "unknown"))
except Exception as exc:
    print("sam2 import failed:", repr(exc))
PY
ls -lh checkpoints
echo "OK: SAM2 环境就绪（容器内路径 ${REPO}）"
