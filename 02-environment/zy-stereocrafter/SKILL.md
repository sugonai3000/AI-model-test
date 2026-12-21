---
name: zy-stereocrafter
description: 在客户现场 DCU 测试设备上为 StereoCrafter（单目转立体视频）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装依赖、编译 Forward-Warp、下载三组权重并应用源码补丁时使用。
agent_created: true
---

# StereoCrafter 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 StereoCrafter 环境：拉镜像、建容器、装依赖、改写并编译 Forward-Warp、下载 SVD/DepthCrafter/StereoCrafter 权重、修补源码（write_video、窗口/重叠、分辨率补边）。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：默认 `6af00fc63a71`（本地镜像 ID）。本地不存在时向使用者确认仓库地址，用 `IMAGE=<仓库/镜像:tag>` 传入。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` `scp` 到设备。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 可选：IMAGE=<仓库/镜像:tag> CONTAINER=zy-stereocrafter
```

`provision.sh`（容器内，幂等）：
- clone `--recursive https://github.com/TencentARC/StereoCrafter` → `/workspace/StereoCrafter`
- apt 安装 `ffmpeg build-essential`；过滤 torch/torchvision/xformers 行；约束 torch/torchvision/flash-attn 版本且 `numpy<2`；安装 requirements + `imageio imageio-ffmpeg ftfy einops ninja modelscope`
- Forward-Warp 适配并编译（成功后写标记文件 `.zy_forward_warp_built`，重跑跳过）：
  - `forward_warp_cuda_kernel.cu`：`THC/THCAtomics.cuh`→`ATen/cuda/Atomic.cuh`，`.type(),`→`.scalar_type(),`，`.data<`→`.data_ptr<`
  - `forward_warp.h`：`CUDA_NUM_THREADS 1024`→`256`
  - 卸载 `kernels`、`peft`；`PYTORCH_ROCM_ARCH=gfx938`、`MAX_JOBS=2` 下 `--no-build-isolation --no-deps` 安装 `Forward_Warp/cuda` 与 `Forward-Warp`
- 权重：`weights/stable-video-diffusion-img2vid-xt-1-1`、`weights/DepthCrafter`、`weights/StereoCrafter/unet_diffusers`
- 源码补丁：
  - `depth_splatting_inference.py`：`write_video` 改 imageio；`window_size 70→23`、`overlap 25→3`
  - `inpainting_inference.py`：128 对齐裁切改为 replicate 补边，输出后裁回原尺寸（保留完整 720p/1080p）

## 验证（可选，冒烟）

```bash
docker exec -it zy-stereocrafter bash
source /opt/dtk/env.sh
cd /workspace/StereoCrafter
export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}" HIP_VISIBLE_DEVICES=0

mkdir -p testdata outputs/720p outputs/1080p
ffmpeg -y -i source_video/camel.mp4 -vf 'scale=1280:720,setsar=1' -frames:v 43 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p testdata/test_720p_43f.mp4

# 阶段一：深度估计 + 重投影
python3 depth_splatting_inference.py \
  --pre_trained_path ./weights/stable-video-diffusion-img2vid-xt-1-1 \
  --unet_path ./weights/DepthCrafter \
  --input_video_path ./testdata/test_720p_43f.mp4 \
  --output_video_path ./outputs/720p/test_720p_43f_splatting_results.mp4 \
  --process_length 43 --batch_size 1

# 阶段二：遮挡修复，生成立体视频
python3 inpainting_inference.py \
  --pre_trained_path ./weights/stable-video-diffusion-img2vid-xt-1-1 \
  --unet_path ./weights/StereoCrafter \
  --input_video_path ./outputs/720p/test_720p_43f_splatting_results.mp4 \
  --save_dir ./outputs/720p --frames_chunk 23 --overlap 3 --tile_num 1
```

1080p 测试把 scale 改 `1920:1080`、目录换 `1080p`。

## 排障
- Forward-Warp 编译失败：确认已 `source /opt/dtk/env.sh`，删除 `/workspace/StereoCrafter/.zy_forward_warp_built` 后重跑 `provision.sh`。
- `inpainting_inference.py` 报「未找到原始裁切代码」：仓库版本变了，对照 `references/adaptation-record.md` 手工改。
- 输出高度变成 640/1024：说明 inpainting 补丁未生效。
