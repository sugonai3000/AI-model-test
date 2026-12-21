---
name: zy-depthcrafter
description: 在客户现场 DCU 测试设备上为 DepthCrafter（长序列视频深度估计）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装锁定版本的依赖、下载 DepthCrafter 与 SVD-XT 权重并修补 set_seed 导入时使用。
agent_created: true
---

# DepthCrafter 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 DepthCrafter 环境：拉镜像、建容器、锁版本装依赖、下载两组权重、修补源码导入。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：默认 `6af00fc63a71`（本地镜像 ID）。本地不存在时向使用者确认仓库地址，用 `IMAGE=<仓库/镜像:tag>` 传入。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` `scp` 到设备。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 可选：IMAGE=<仓库/镜像:tag> CONTAINER=zy-depthcrafter
```

`provision.sh`（容器内，幂等）：
- clone `https://github.com/tencent/DepthCrafter` 并固定到提交 `e5186120a71ecb56b69f9e89654198b4eadfaf60` → `/workspace/DepthCrafter`；`git lfs pull`
- apt 安装 `ffmpeg time git-lfs`；卸载容器自带 `kernels`、`peft`
- 生成 `constraints-dcu.txt`（torch/torchvision/flash-attn 锁当前版本，`numpy<2`），按记录锁定版本安装：`diffusers==0.35.2`、`transformers==4.57.3`、`accelerate==1.12.0`、`huggingface-hub==0.36.2`、`decord==0.6.0`、`fire==0.7.1`、`matplotlib==3.10.7`、`mediapy==1.2.4`，以及 safetensors/imageio/imageio-ffmpeg/modelscope
- 源码修补：`depthcrafter/inference.py` 中 `from diffusers.training_utils import set_seed` → `from accelerate.utils import set_seed`（避免加载训练工具的可选依赖）
- 权重下载到 `weights/DepthCrafter`（config.json + diffusion_pytorch_model.safetensors）与 `weights/stable-video-diffusion-img2vid-xt`（model_index / scheduler / feature_extractor / image_encoder / vae）

## 验证（可选，冒烟）

```bash
docker exec -it zy-depthcrafter bash
source /opt/dtk/env.sh
cd /workspace/DepthCrafter
export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}" HIP_VISIBLE_DEVICES=0

mkdir -p testdata
ffmpeg -y -i examples/example_02.mp4 -vf 'fps=24,scale=1024:576,setsar=1' -frames:v 100 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p testdata/test_1024x576_100f.mp4

python3 run.py \
  --video_path testdata/test_1024x576_100f.mp4 \
  --save_folder outputs/1024x576_100f \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None --process_length 100 --max_res 1024 --target_fps -1 \
  --num_inference_steps 5 --guidance_scale 1.0 \
  --window_size 110 --overlap 25 --seed 42 --save_npz True
```

高清/长序列：`--max_res 1920 --process_length 200` 必须显式指定 `--max_res`，否则默认 1024 会缩小；极限档位 2048×1152 / 2560×1408 / 3072×1728 / 3840×2176 均满足 64 倍数对齐。

## 排障
- `ImportError: diffusers.training_utils` 相关：确认 set_seed 补丁已生效（grep `accelerate.utils import set_seed`）。
- LFS 素材是指针文件：`git lfs install && git lfs pull`。
- 详情见 `references/adaptation-record.md`。
