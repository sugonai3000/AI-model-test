---
name: zy-m2svid
description: 在客户现场 DCU 测试设备上为 M2SVid（单目转立体视视频 SGM 修复）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装该模型依赖与四组权重、并打上 xformers/torchvision 兼容补丁时使用。
agent_created: true
---

# M2SVid 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 M2SVid 环境：拉镜像、建容器、装依赖 + ffmpeg、下载 4 组权重、应用 DCU 兼容补丁。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：必须拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：默认 `6af00fc63a71`（记录中的本地镜像 ID）。本地不存在时向使用者确认仓库地址，用 `IMAGE=<仓库/镜像:tag>` 传入。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` 目录 `scp` 到设备再运行。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 可选：IMAGE=<仓库/镜像:tag> CONTAINER=zy-m2svid
```

`bootstrap.sh`：拉取/校验镜像 → 创建或复用容器（`/dev/kfd,/dev/mkfd,/dev/dri`、`-v /opt/hyhal`、`--shm-size=16G`、`--ipc=host`、`--network=host`、`WORK_DIR -> /workspace`）→ 容器内执行 `provision.sh`。

`provision.sh`（容器内，幂等）：
- `git clone --recursive https://github.com/google-research/m2svid.git` → `/workspace/m2svid`
- apt 安装 ffmpeg；pip 安装 pytorch-lightning / kornia==0.6.9 / diffusers / einops / open_clip_torch / modelscope / decord 等
- 权重下载到 `ckpts/`：
  - `ckpts/m2svid_weights.pt`（SGM 主模型，google storage）
  - `ckpts/open_clip_pytorch_model.bin`（CLIP ViT-H-14）
  - `ckpts/depthcrafter/`（DepthCrafter，对应 `--unet_path ckpts/depthcrafter`）
  - `ckpts/svd/`（SVD-XT VAE + image encoder，对应 `--pre_train_path ckpts/svd`）
  - 注：原始记录 `--local-dir` 写到 `ckpts` 根，但推理参数指向子目录，本技能统一落到子目录
- 兼容补丁（DCU 无可用 xformers，dtk 版 torchvision 无 video 模块）：
  - 4 个 yaml（`configs/m2svid.yaml`、`configs/m2svid_no_fullatten.yaml`、`configs/testing/pretrained_m2svid.yaml`、`configs/testing/pretrained_m2svid_no_fullatten.yaml`）：`softmax-xformers`→`softmax`，`vanilla-xformers`→`vanilla`
  - `inpaint_and_refine.py`：在 `import torchvision.io` 后插入 `write_video` 兼容层（imageio 实现）

## 验证（可选，冒烟）

```bash
docker exec -it zy-m2svid bash
cd /workspace/m2svid
mkdir -p assets
ffmpeg -y -i demo/input.mp4 \
  -vf "crop=512:256,scale=1024:512:flags=lanczos,fps=8,setsar=1" \
  -frames:v 25 -an -c:v libx264 -preset slow -crf 16 -pix_fmt yuv420p \
  assets/demo_1024x512.mp4
VID=assets/demo_1024x512.mp4; NAME=$(basename "$VID" .mp4)

# 1) 深度估计
PYTHONPATH="third_party/DepthCrafter/:${PYTHONPATH}" \
python third_party/DepthCrafter/run.py --video-path "$VID" \
  --save_folder outputs/depthcrafter --save_npz True \
  --num_inference_steps 25 --max_res 1024 \
  --unet_path ckpts/depthcrafter --pre_train_path ckpts/svd

# 2) 重投影 + 遮挡遮罩
PYTHONPATH="./:./third_party/Hi3D-Official/:./third_party/pytorch-msssim/:${PYTHONPATH}" \
python warping.py --video_path "$VID" --depth_path "outputs/depthcrafter/${NAME}.npz" \
  --output_path_reprojected "outputs/reprojected/${NAME}_reprojected.mp4" \
  --output_path_mask "outputs/reprojected/${NAME}_reprojected_mask.mp4" \
  --disparity_perc 0.05

# 3) SGM 扩散修复
export PYTHONPATH="./:./third_party/Hi3D-Official/:./third_party/pytorch-msssim/:${PYTHONPATH}"
python inpaint_and_refine.py --mask_antialias 0 --model_config configs/m2svid.yaml \
  --ckpt ckpts/m2svid_weights.pt --video_path "$VID" \
  --reprojected_path "outputs/reprojected/${NAME}_reprojected.mp4" \
  --reprojected_mask_path "outputs/reprojected/${NAME}_reprojected_mask.mp4" \
  --output_folder outputs/m2svid
```

## 排障
- 子模块目录为空导致 import 失败：进容器执行 `git submodule update --init --recursive`。
- `NameError: xformers` / `torchvision.io.write_video` 不存在：重跑 `provision.sh`，补丁是幂等的。
- 原始 diff 与说明见 `references/adaptation-record.md`。
