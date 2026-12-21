#!/usr/bin/env bash
# SeedVR2 (3B) · 容器内环境安装（幂等，可重复执行）
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PIP_MIRROR="${PIP_MIRROR:-https://mirrors.aliyun.com/pypi/simple/}"
WORK=/workspace
REPO="${WORK}/SeedVR"

if [ -f /opt/dtk/env.sh ]; then set +u; source /opt/dtk/env.sh; set -u; fi

echo "== [1/5] 获取代码 =="
if [ ! -d "${REPO}/.git" ]; then
  git clone https://github.com/bytedance-seed/SeedVR.git "${REPO}" \
    || git clone https://gh-proxy.com/https://github.com/bytedance-seed/SeedVR.git "${REPO}"
fi
cd "${REPO}"

echo "== [2/5] 系统依赖 + Python 依赖 =="
apt-get update -qq
apt-get install -y -qq --no-install-recommends libgl1 libglib2.0-0 ffmpeg
apt-get clean
sed -E '/^[[:space:]]*(torch|torchvision|torchaudio|xformers)([[:space:]]|[<>=!~]|$)/d' \
  requirements.txt > requirements-dcu.txt
python3 -m pip install -r requirements-dcu.txt -i "${PIP_MIRROR}"
python3 -m pip install mediapy imageio imageio-ffmpeg modelscope -i "${PIP_MIRROR}"

echo "== [3/5] 下载权重 SeedVR2-3B =="
mkdir -p ckpts
if [ ! -s ckpts/seedvr2_ema_3b.pth ] || [ ! -s ckpts/ema_vae.pth ]; then
  modelscope download bytedance-community/SeedVR2-3B \
    seedvr2_ema_3b.pth ema_vae.pth --local-dir ckpts
fi

echo "== [4/5] 应用 DCU 兼容补丁 =="
python3 - <<'PY'
from pathlib import Path
import re

# 1) apex 无适配版本：fusedrms -> rms（diffusers RMSNorm），fusedln -> layer（nn.LayerNorm）
def fix_config(path):
    p = Path(path)
    if not p.exists():
        print('skip missing', path)
        return
    out, changed = [], 0
    pat = re.compile(r'^(\s*(?:vid_out_norm|txt_in_norm|norm|qk_norm):\s*)(fusedrms|fusedln)(\s*)$')
    for line in p.read_text().splitlines(keepends=True):
        body = line.rstrip('\n')
        m = pat.match(body)
        if m:
            newval = 'rms' if m.group(2) == 'fusedrms' else 'layer'
            line = m.group(1) + newval + m.group(3) + ('\n' if line.endswith('\n') else '')
            changed += 1
        out.append(line)
    if changed:
        p.write_text(''.join(out))
    print(('patched ' if changed else 'no-op '), path)

for cfg in ['configs_3b/main.yaml', 'configs_7b/main.yaml', 'configs_3b/main_2k.yaml', 'configs_3b/main_4k.yaml']:
    fix_config(cfg)

# 2) inference_seedvr2_3b.py：read_video 兼容层（dtk 版 torchvision 裁掉了 video 模块）
p = Path('projects/inference_seedvr2_3b.py')
s = p.read_text()
if 'dtk 版 torchvision 裁掉了 video 模块' not in s:
    old = 'from torchvision.io.video import read_video\n'
    assert old in s, '未找到 read_video 导入行，请检查仓库版本'
    new = '''try:
    from torchvision.io.video import read_video
except ImportError:  # dtk 版 torchvision 裁掉了 video 模块，用 mediapy 补齐
    import numpy as _np
    import imageio.v2 as _iio

    def read_video(path, output_format="TCHW", **kwargs):
        arr = _np.asarray(mediapy.read_video(path))  # (T,H,W,C) uint8
        if arr.ndim == 3:
            arr = arr[..., None]
        if arr.shape[-1] == 1:
            arr = _np.repeat(arr, 3, axis=-1)
        video = torch.from_numpy(_np.ascontiguousarray(arr)).permute(0, 3, 1, 2)
        with _iio.get_reader(path) as _r:
            _fps = float(_r.get_meta_data().get("fps", 24.0))
        return video, None, {"video_fps": _fps}
'''
    s = s.replace(old, new, 1)
    p.write_text(s)
    print('patched projects/inference_seedvr2_3b.py')
else:
    print('projects/inference_seedvr2_3b.py 已打过补丁')
PY

# 3) 新增 patch_sdpa.py：超长序列 SDPA 分块，规避 hipblasSgemmStridedBatched int32 stride 溢出
cat > "${REPO}/patch_sdpa.py" <<'PY'
"""DCU 适配：超长序列的 SDPA 改成分块计算。

VAE temporal slicing 让 attention 的 batch=(b f)=4，2K 下 spatial 序列 57600，
单 batch 项的注意力矩阵 57600^2=3.32e9 超过 int32，hipblasSgemmStridedBatched
的 stride 溢出 → HIPBLAS_STATUS_INVALID_VALUE。按 query 分块后每次只算
chunk x seq，数值与原实现完全等价（softmax 逐 query 行独立）。
"""
import torch
import torch.nn.functional as F

_ORIG = F.scaled_dot_product_attention      # 存下原函数
_CHUNK = 4096                               # 每次只算 4096 行 query


def _chunked_sdpa(query, key, value, attn_mask=None, dropout_p=0.0,
                  is_causal=False, **kwargs):
    if attn_mask is not None or is_causal:                    # 带 mask / 因果的不动
        return _ORIG(query, key, value, attn_mask=attn_mask,
                     dropout_p=dropout_p, is_causal=is_causal, **kwargs)

    seq_q = query.shape[-2]
    if seq_q <= _CHUNK:                                       # 短序列（720p）原样走
        return _ORIG(query, key, value, dropout_p=dropout_p,
                     is_causal=False, **kwargs)

    outs = []
    for i in range(0, seq_q, _CHUNK):                         # 按 query 维切块
        q = query[..., i:i + _CHUNK, :].contiguous()
        outs.append(
            _ORIG(q, key, value, dropout_p=dropout_p,
                  is_causal=False, **kwargs)
        )
    return torch.cat(outs, dim=-2)


F.scaled_dot_product_attention = _chunked_sdpa           # ← 全局替换
torch.nn.functional.scaled_dot_product_attention = _chunked_sdpa
PY

# 4) 新增 run_infer_3b.py：先注入分块 SDPA，再以 __main__ 跑官方推理脚本
cat > "${REPO}/run_infer_3b.py" <<'PY'
"""DCU 安全启动器：先注入分块 SDPA，再以 __main__ 身份跑官方推理脚本。

放在仓库根目录执行，顺带解决 from data.* / from common.* 的导入路径问题。
必须用 torchrun 启动（init_torch 走 env:// rendezvous，需要 MASTER_ADDR）：
  torchrun --nproc-per-node 1 run_infer_3b.py --video_path ... --res_h 1440 --res_w 2560
"""
import runpy

import patch_sdpa  # noqa: F401  注入分块 SDPA

runpy.run_path("projects/inference_seedvr2_3b.py", run_name="__main__")
PY

echo "== [5/5] 校验 =="
python3 - <<'PY'
import torch
print("torch:", torch.__version__)
print("cuda_available:", torch.cuda.is_available(), "device_count:", torch.cuda.device_count())
PY
ls -l ckpts   # 期望 seedvr2_ema_3b.pth=13566090228, ema_vae.pth=1002691902
echo "OK: SeedVR2 环境就绪（容器内路径 /workspace/SeedVR）"
