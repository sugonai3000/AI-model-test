---
name: zy-video-depth-anything
description: 在客户现场 DCU 测试设备上为 Video-Depth-Anything（视频深度估计）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装该模型的依赖/权重并跑通推理时使用。
agent_created: true
---

# Video-Depth-Anything 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 Video-Depth-Anything 环境：拉取镜像 → 创建容器 → 装 Python 依赖（卸载冲突的 xformers）→ 下载权重 → 校验。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：脚本没有默认目录，必须拿到宿主机上的绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`）。未给出就先问。
2. **镜像**：记录里的 `6af00fc63a71` 是本地镜像 ID。若设备上不存在该 ID，向使用者确认镜像仓库地址，用 `IMAGE=<仓库/镜像:tag>` 传入。
3. 执行位置为已登录的 DCU 宿主机（有 docker 权限）。若设备为远程 SSH：先把本技能 `scripts/` 目录整体 `scp` 到设备（如 `/tmp/zy-vda-scripts/`），再执行。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 需要指定镜像 / 容器名时：
WORK_DIR=/path/to/work IMAGE=<仓库/镜像:tag> CONTAINER=zy-vda bash <技能目录>/scripts/bootstrap.sh
```

`bootstrap.sh` 做三件事：`docker pull`（本地无镜像时）→ 创建或复用容器（`--device=/dev/kfd,/dev/mkfd,/dev/dri`、`-v /opt/hyhal`、`--shm-size=16G`、`--ipc=host`、`--network=host`、`WORK_DIR -> /workspace`）→ `docker cp` 并执行 `provision.sh`。

`provision.sh`（容器内，幂等）：
- clone `https://github.com/DepthAnything/Video-Depth-Anything` → `/workspace/Video-Depth-Anything`
- 生成 `requirements-dcu.txt`：过滤 requirements.txt 中 torch/torchvision/torchaudio/xformers 行，`pip install --no-deps`（阿里云源）
- 补装 `pyparsing>=3.1`、`cycler`、`kiwisolver`（`--no-deps`）
- `pip uninstall -y xformers`：容器预装 xformers 0.0.23 为 CUDA 12.1 wheel，DCU 缺 `libcudart.so.12`，加速算子不可用且会被代码误判为可用
- `get_weights.sh` 中 `huggingface.co` 替换为 `hf-mirror.com` 后下载权重到 `checkpoints/`

## 验证（可选，冒烟）

```bash
docker exec -it zy-vda bash
cd /workspace/Video-Depth-Anything
FF=/usr/local/lib/python3.10/dist-packages/imageio_ffmpeg/binaries/ffmpeg-linux64-v4.2.2
# 若 FF 不存在：FF=$(python3 -c "import imageio_ffmpeg;print(imageio_ffmpeg.get_ffmpeg_exe())")
mkdir -p testdata outputs
SRC=assets/example_videos/Tokyo-Walk_rgb.mp4

$FF -y -i $SRC -vf scale=1280:720:flags=lanczos -frames:v 80 \
  -c:v libx264 -crf 16 -pix_fmt yuv420p -an testdata/test_720p_80f.mp4

time PYTHONPATH=. python3 run.py \
  --input_video ./testdata/test_720p_80f.mp4 \
  --output_dir ./outputs/720p80f_vits \
  --encoder vits --max_res 1280 --max_len 80 --save_npz
# 1080p/50帧：scale=1920:1080 -frames:v 50，--max_res 1920 --max_len 50
```

## 排障
- `docker pull 6af00fc63a71` 报错：这是本地镜像 ID，向使用者要镜像仓库地址后用 `IMAGE=` 重传。
- 容器已存在但 `/workspace` 挂载与 `WORK_DIR` 不一致：换 `CONTAINER=zy-vda-2`。
- 更多细节与原始输出见 `references/adaptation-record.md`。
