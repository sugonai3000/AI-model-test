# zy-seedvr2 · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 451-708 行，仅作排障与测试命令参考。

# SeedVR2
>test-use-3
## 部署环境
```shell
git clone https://gh-proxy.com/https://github.com/bytedance-seed/SeedVR.git
cd SeedVR

# 修改requirements.txt，删除torch相关内容
vi requirements.txt
pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple/

apt-get update -qq && apt-get install -y -qq --no-install-recommends libgl1 libglib2.0-0
apt-get install -y -qq --no-install-recommends ffmpeg
```

## 权重下载
```shell
pip install modelscope -i https://mirrors.aliyun.com/pypi/simple/
mkdir -p ckpts
modelscope download bytedance-community/SeedVR2-3B \
  seedvr2_ema_3b.pth ema_vae.pth --local-dir ckpts
ls -l ckpts   # 期望 13566090228 / 1002691902
```

## 配置改动
由于没有apex相匹配的适配版本，需要修改部分配置
### 改动清单

| 文件 | 原始行号 | 改动 |
|---|---|---|
| `configs_3b/main.yaml` | 14 / 16 / 22 / 26 | 3 处 `fusedrms`→`rms`，1 处 `fusedln`→`layer` |
| `configs_7b/main.yaml` | 20 / 25 | `fusedrms`→`rms`（本次不测 7B，一并改掉，否则以后跑 7B 会崩） |
| `projects/inference_seedvr2_3b.py` | 第 36 行 | 新增 15 行 `read_video` 兼容层 |

### diff

**① 配置（3B 四个字段全在 `dit.model` 下）**

```diff
-    vid_out_norm: fusedrms
+    vid_out_norm: rms
-    txt_in_norm: fusedln
+    txt_in_norm: layer
-    norm: fusedrms
+    norm: rms
-    qk_norm: fusedrms
+    qk_norm: rms
```

`get_norm_layer()` 里 `rms` 走 diffusers 的 `RMSNorm`、`layer` 走 `nn.LayerNorm`，权重键名一致（都只有 `weight`，LayerNorm 另有 `bias`），`strict=True` 加载不缺键。

**② `projects/inference_seedvr2_3b.py` 第 36 行**

```diff
-from torchvision.io.video import read_video
+try:
+    from torchvision.io.video import read_video
+except ImportError:  # dtk 版 torchvision 裁掉了 video 模块，用 mediapy 补齐
+    import numpy as _np
+    import imageio.v2 as _iio
+
+    def read_video(path, output_format="TCHW", **kwargs):
+        arr = _np.asarray(mediapy.read_video(path))  # (T,H,W,C) uint8
+        if arr.ndim == 3:
+            arr = arr[..., None]
+        if arr.shape[-1] == 1:
+            arr = _np.repeat(arr, 3, axis=-1)
+        video = torch.from_numpy(_np.ascontiguousarray(arr)).permute(0, 3, 1, 2)
+        with _iio.get_reader(path) as _r:
+            _fps = float(_r.get_meta_data().get("fps", 24.0))
+        return video, None, {"video_fps": _fps}
 from torchvision.io import read_image
```

调用点（260 行）是 `read_video(path, output_format="TCHW")`，只用 `info["video_fps"]`，签名对得上。写盘走 `mediapy.write_video`，不受 torchvision 裁剪影响。
### 应用

```bash
cd /workspace/SeedVR
patch -p1 < seedvr2_dcu_adapt.patch
```

**seedvr2_dcu_adapt.patch**
```diff
--- a/configs_3b/main.yaml
+++ b/configs_3b/main.yaml
@@ -11,19 +11,19 @@
     vid_in_channels: 33
     vid_out_channels: 16
     vid_dim: 2560
-    vid_out_norm: fusedrms
+    vid_out_norm: rms
     txt_in_dim: 5120
-    txt_in_norm: fusedln
+    txt_in_norm: layer
     txt_dim: ${.vid_dim}
     emb_dim: ${eval:'6 * ${.vid_dim}'}
     heads: 20
     head_dim: 128 # llm-like
     expand_ratio: 4
-    norm: fusedrms
+    norm: rms
     norm_eps: 1.0e-05
     ada: single
     qk_bias: False
-    qk_norm: fusedrms
+    qk_norm: rms
     patch_size: [ 1,2,2 ]
     num_layers: 32 # llm-like
     mm_layers: 10
--- a/configs_7b/main.yaml
+++ b/configs_7b/main.yaml
@@ -17,12 +17,12 @@
     heads: 24
     head_dim: 128 # llm-like
     expand_ratio: 4
-    norm: fusedrms
+    norm: rms
     norm_eps: 1e-5
     ada: single
     qk_bias: False
     qk_rope: True
-    qk_norm: fusedrms
+    qk_norm: rms
     patch_size: [ 1,2,2 ]
     num_layers: 36 # llm-like
     shared_mlp: False
--- a/projects/inference_seedvr2_3b.py
+++ b/projects/inference_seedvr2_3b.py
@@ -33,7 +33,22 @@
     use_colorfix = False
     print('Note!!!!!! Color fix is not avaliable!')
 from torchvision.transforms import Compose, Lambda, Normalize
-from torchvision.io.video import read_video
+try:
+    from torchvision.io.video import read_video
+except ImportError:  # dtk 版 torchvision 裁掉了 video 模块，用 mediapy 补齐
+    import numpy as _np
+    import imageio.v2 as _iio
+
+    def read_video(path, output_format="TCHW", **kwargs):
+        arr = _np.asarray(mediapy.read_video(path))  # (T,H,W,C) uint8
+        if arr.ndim == 3:
+            arr = arr[..., None]
+        if arr.shape[-1] == 1:
+            arr = _np.repeat(arr, 3, axis=-1)
+        video = torch.from_numpy(_np.ascontiguousarray(arr)).permute(0, 3, 1, 2)
+        with _iio.get_reader(path) as _r:
+            _fps = float(_r.get_meta_data().get("fps", 24.0))
+        return video, None, {"video_fps": _fps}
 from torchvision.io import read_image
 import argparse

```

### 新增文件
#### 补丁
**patch_sdpa.py**
位于工作目录下 ,作用是把超长序列的注意力拆块
```python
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

```

#### 推理启动器
**run_infer_3b.py**
位于工作目录下 ,作用是先打补丁，再跑官方脚本的启动器
```python
"""DCU 安全启动器：先注入分块 SDPA，再以 __main__ 身份跑官方推理脚本。

放在仓库根目录执行，顺带解决 from data.* / from common.* 的导入路径问题。
必须用 torchrun 启动（init_torch 走 env:// rendezvous，需要 MASTER_ADDR）：
  torchrun --nproc-per-node 1 run_infer_3b.py --video_path ... --res_h 1440 --res_w 2560
"""
import runpy

import patch_sdpa  # noqa: F401  注入分块 SDPA

runpy.run_path("projects/inference_seedvr2_3b.py", run_name="__main__")

```

## 创建素材
```shell
mkdir -p test_videos_720p test_videos_1080p

# 先拼 720p 基准（复用 ProPainter 那套 bmx-trees 帧序列）
ffmpeg -y -v error -stream_loop 1 -start_number 0 -i ../ProPainter/inputs/object_removal/bmx-trees/%05d.jpg \
  -vf "scale=1280:720:flags=lanczos,fps=24" -frames:v 100 \
  -c:v libx264 -crf 18 -pix_fmt yuv420p test_videos_720p/720p100.mp4

# 1080p / 97 帧
ffmpeg -y -stream_loop 1 -start_number 0 -i ../ProPainter/inputs/object_removal/bmx-trees/%05d.jpg \
  -vf "scale=1920:1080:flags=lanczos,fps=24" -frames:v 97 \
  -c:v libx264 -crf 18 -pix_fmt yuv420p test_videos_1080p/1080p97.mp4
```

![[Pasted image 20261205134849.png]]

## 推理测试

### 2K测试
```shell
cd /workspace/zy_ws/SeedVR && source /opt/dtk/env.sh && export PYTHONPATH=$PWD
cp configs_3b/main_2k.yaml configs_3b/main.yaml
mkdir -p results_2k
torchrun --nproc-per-node 1 --master-port 29511 run_infer_3b.py \
  --video_path ./test_videos_720p --output_dir ./results_2k \
  --res_h 1440 --res_w 2560 --sp_size 1 --seed 666
```
![[Pasted image 20261205225626.png]]
### 4K测试
```shell
cd /workspace/zy_ws/SeedVR && source /opt/dtk/env.sh && export PYTHONPATH=$PWD
cp configs_3b/main_4k.yaml configs_3b/main.yaml      # 关键：causal缓存放CPU + 上采样分片
mkdir -p results_4k
torchrun --nproc-per-node 4 --master-port 29540 run_infer_3b.py \
  --video_path ./test_videos_4k_src --output_dir ./results_4k \
  --res_h 2160 --res_w 3840 --sp_size 4 --seed 666
cp configs_3b/main_2k.yaml configs_3b/main.yaml      # 跑完恢复成2K配置
```
![[Pasted image 20261205225823.png]]
