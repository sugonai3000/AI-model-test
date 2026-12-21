# zy-m2svid · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 106-334 行，仅作排障与测试命令参考。

# M2SVid
镜像：6af00fc63a71

```
docker run -it \
  --name test-use-1 \
  --network=host \
  --ipc=host \
  --shm-size=16G \
  --device=/dev/kfd \
  --device=/dev/mkfd \
  --device=/dev/dri \
  -v /opt/hyhal:/opt/hyhal \
  -v /data/model/:/models/ \
  -v /data/home/USER:/workspace/ \
  --group-add video \
  --cap-add=SYS_PTRACE \
  --security-opt seccomp=unconfined \
  6af00fc63a71 \
  /bin/bash
```

## 部署环境
```shell
git clone --recursive https://github.com/google-research/m2svid.git
cd m2svid
# 依赖安装
pip install pytorch-lightning lightning-utilities torchmetrics ffmpeg-python -i https://mirrors.aliyun.com/pypi/simple/
pip install kornia==0.6.9 matplotlib imageio safetensors diffusers einops omegaconf -i https://mirrors.aliyun.com/pypi/simple/
pip install open_clip_torch ftfy -i https://mirrors.aliyun.com/pypi/simple/
pip install modelscope -i https://mirrors.aliyun.com/pypi/simple/
pip install fire -i https://mirrors.aliyun.com/pypi/simple/
pip install mediapy -i https://mirrors.aliyun.com/pypi/simple/
pip install decord -i https://mirrors.aliyun.com/pypi/simple/
pip install fire -i https://mirrors.aliyun.com/pypi/simple/

# 安装ffmpeg
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends ffmpeg
apt-get clean
```

## 下载权重

### 权重1：SGM 修复主模型（被测目标本体）
```shell
cd ~/zy_ws/m2svid
mkdir -p ckpts
curl -L -C - --retry 8 --retry-delay 3 --retry-all-errors \
  -o ckpts/m2svid_weights.pt \
  https://storage.googleapis.com/gresearch/m2svid/m2svid_weights.pt
```

### 权重2：CLIP ViT-H-14 图像编码器（SGM 的条件输入）
```shell
modelscope download AI-ModelScope/CLIP-ViT-H-14-laion2B-s32B-b79k \
  open_clip_pytorch_model.bin \
  --local-dir /workspace/zy_ws/m2svid/ckpts
```

### 权重3：DepthCrafter UNet（深度估计）
```shell
modelscope download AI-ModelScope/DepthCrafter \
  --local-dir /data/home/USER/zy_ws/m2svid/ckpts
```

### 权重4：SVD-XT 的 VAE + 图像编码器（深度估计的底座）
```shell
modelscope download AI-ModelScope/stable-video-diffusion-img2vid-xt \
  model_index.json \
  scheduler/scheduler_config.json \
  feature_extractor/preprocessor_config.json \
  vae/config.json \
  vae/diffusion_pytorch_model.fp16.safetensors \
  image_encoder/config.json \
  image_encoder/model.fp16.safetensors \
  --local-dir /workspace/zy_ws/m2svid/ckpts
```

## 构造测试视频（1024x512）
```shell
cd /workspace/zy_ws/m2svid && mkdir -p assets

# 通过官方demo转为1024×512
ffmpeg -y -i demo/input.mp4 \
  -vf "crop=512:256,scale=1024:512:flags=lanczos,fps=8,setsar=1" \
  -frames:v 25 -an \
  -c:v libx264 -preset slow -crf 16 -pix_fmt yuv420p \
  assets/demo_1024x512.mp4
```

![[Pasted image 20261128081140.png]]

## 推理测试
### 深度估计
```shell
cd /workspace/zy_ws/m2svid
VID=assets/demo_1024x512.mp4
NAME=$(basename "$VID" .mp4)

PYTHONPATH="third_party/DepthCrafter/:${PYTHONPATH}" \
python third_party/DepthCrafter/run.py \
  --video-path "$VID" \
  --save_folder outputs/depthcrafter \
  --save_npz True --num_inference_steps 25 --max_res 1024 \
  --unet_path ckpts/depthcrafter \
  --pre_train_path ckpts/svd
```
![[Pasted image 20261128081939.png]]

产出：
![[Pasted image 20261128082134.png]]

![[Pasted image 20261128082155.png]]

![[Pasted image 20261128082213.png]]

### 重投影 + 遮挡遮罩
```
PYTHONPATH="./:./third_party/Hi3D-Official/:./third_party/pytorch-msssim/:${PYTHONPATH}" \
python warping.py \
  --video_path "$VID" \
  --depth_path "outputs/depthcrafter/${NAME}.npz" \
  --output_path_reprojected "outputs/reprojected/${NAME}_reprojected.mp4" \
  --output_path_mask "outputs/reprojected/${NAME}_reprojected_mask.mp4" \
  --disparity_perc 0.05
```

![[Pasted image 20261128082511.png]]

**产出**
#### 重投影
![[Pasted image 20261128082550.png]]

#### 遮罩
![[Pasted image 20261128082659.png]]

### SGM 扩散修复
```
cd /workspace/zy_ws/m2svid
export PYTHONPATH="./:./third_party/Hi3D-Official/:./third_party/pytorch-msssim/:${PYTHONPATH}"

python inpaint_and_refine.py \
  --mask_antialias 0 --model_config configs/m2svid.yaml \
  --ckpt ckpts/m2svid_weights.pt \
  --video_path assets/demo_1024x512.mp4 \
  --reprojected_path outputs/reprojected/demo_1024x512_reprojected.mp4 \
  --reprojected_mask_path outputs/reprojected/demo_1024x512_reprojected_mask.mp4 \
  --output_folder outputs/m2svid
```

#### 问题处理
![[Pasted image 20261128084042.png]]

DCU 无可用 xformers（CUDA 12.1 wheel，见上），三处依赖它的接口需改为 PyTorch 原生实现；另 torchvision 缺 video 模块。共改 5 个文件。

##### 修改方法

**改动清单**

| 文件 | 行号（改前） | 改动 |
| --- | --- | --- |
| `configs/m2svid.yaml` | 55 / 110 / 147 | 1 处 `softmax-xformers`→`softmax`，2 处 `vanilla-xformers`→`vanilla` |
| `configs/m2svid_no_fullatten.yaml` | 54 / 108 / 145 | 同上 |
| `configs/testing/pretrained_m2svid.yaml` | 116 / 171 / 208 | 同上 |
| `configs/testing/pretrained_m2svid_no_fullatten.yaml` | 116 / 170 / 207 | 同上 |
| `inpaint_and_refine.py` | 第 25 行后 | 新增 19 行 `write_video` 兼容层 |

`configs/training/` 与 `third_party/` 未改动。

**原因**
1、`attn_type: vanilla-xformers` → `vanilla`：`make_attn()` 把前者映射到 `MemoryEfficientAttnBlock`，其 forward 在 `model.py:249` 无条件调 `xformers.ops.memory_efficient_attention` → `NameError`。改 `vanilla` 走 `AttnBlock`（`F.scaled_dot_product_attention`），两者数学等价，且与官方主 VAE 的配置一致。
2、 `spatial_transformer_attn_type: softmax-xformers` → `softmax`：`video_attention.py:41` 直接 `ATTENTION_MODES[attn_mode]` 查表，**没有** 2D 侧那种 `not XFORMERS_IS_AVAILABLE` 自动降级，拿到 `MemoryEfficientCrossAttention` 后在 `attention.py:417` 访问 `xformers.__version__` → `NameError`。改 `softmax` 走 `CrossAttention`。
3、`inpaint_and_refine.py` 增加 `write_video` 兼容层：dtk 版 torchvision 未编入 video 模块，`torchvision.io` 下 `write_video`/`read_video` 均不存在，而脚本第 100 行要调它。用 imageio 补一个同签名实现，调用处不改。

**diff：`configs/m2svid.yaml`**（其余 3 个 YAML 为相同替换，行号见上表）

```diff
--- a/configs/m2svid.yaml
+++ b/configs/m2svid.yaml
@@ -52,7 +52,7 @@
         context_dim: 1024
-        spatial_transformer_attn_type: softmax-xformers
+        spatial_transformer_attn_type: softmax
         extra_ff_mix_layer: True
@@ -107,7 +107,7 @@
                   ddconfig:
-                    attn_type: vanilla-xformers
+                    attn_type: vanilla
                     double_z: True
@@ -144,7 +144,7 @@
                   ddconfig:
-                    attn_type: vanilla-xformers
+                    attn_type: vanilla
                     double_z: True
```

**diff：`inpaint_and_refine.py`**

```diff
@@ -23,6 +23,19 @@
 import torch
 import numpy as np
 import torchvision.io
+
+# --- DCU compatibility shim: torchvision.io.write_video -----------------------
+# dtk 版 torchvision 未编入 video 模块，无 write_video / read_video。
+# 用 imageio + imageio-ffmpeg 提供等价实现，保持原调用签名不变。
+if not hasattr(torchvision.io, "write_video"):
+    def _write_video_fallback(path, video_array, fps, options=None):
+        import imageio.v2 as _imageio
+        crf = str((options or {}).get("crf", "17"))
+        _imageio.mimsave(
+            path, video_array, fps=int(fps), codec="libx264",
+            quality=None, ffmpeg_params=["-crf", crf, "-pix_fmt", "yuv420p"],
+        )
+    torchvision.io.write_video = _write_video_fallback
 from omegaconf import OmegaConf
 from sgm.util import instantiate_from_config
```

#### 修复
![[Pasted image 20261128090235.png]]

#### 对比
![[Pasted image 20261128090309.png]]
![[Pasted image 20261128090327.png]]
