---
name: zy-seedvr2
description: 在客户现场 DCU 测试设备上为 SeedVR2 3B（视频超分/修复）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装该模型依赖、权重、兼容补丁与分块 SDPA 启动器时使用。
agent_created: true
---

# SeedVR2 (3B) 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 SeedVR2 3B 环境：拉镜像、建容器、装依赖、下载 3B 权重、无 apex 配置改写、`read_video` 兼容层、分块 SDPA 补丁与启动器。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：默认 `6af00fc63a71`（记录中 test-use-3 未写明镜像，沿用同批镜像 ID）。本地不存在时向使用者确认仓库地址，用 `IMAGE=<仓库/镜像:tag>` 传入。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` `scp` 到设备。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 可选：IMAGE=<仓库/镜像:tag> CONTAINER=zy-seedvr2
```

`provision.sh`（容器内，幂等）：
- clone SeedVR（`https://github.com/bytedance-seed/SeedVR`，失败回退 `gh-proxy.com`）→ `/workspace/SeedVR`
- apt 安装 `libgl1 libglib2.0-0 ffmpeg`；过滤 torch 行后安装 requirements；补装 `mediapy imageio imageio-ffmpeg modelscope`
- 下载 `bytedance-community/SeedVR2-3B` 的 `seedvr2_ema_3b.pth`（13566090228 B）、`ema_vae.pth`（1002691902 B）到 `ckpts/`
- 配置改写（无适配 apex）：`configs_3b/main.yaml` 3 处 `fusedrms`→`rms`、1 处 `fusedln`→`layer`；`configs_7b/main.yaml` 2 处 `fusedrms`→`rms`（存在 `main_2k.yaml` / `main_4k.yaml` 时一并改）
- `projects/inference_seedvr2_3b.py`：`read_video` 兼容层（dtk 版 torchvision 裁掉 video 模块，用 mediapy/imageio 补齐）
- 在仓库根生成 `patch_sdpa.py`（超长序列 SDPA 按 query 分块，规避 int32 stride 溢出）和 `run_infer_3b.py`（先注入补丁再跑官方推理脚本）

## 验证（可选，冒烟）

```bash
docker exec -it zy-seedvr2 bash
cd /workspace/SeedVR && source /opt/dtk/env.sh && export PYTHONPATH=$PWD

# 准备 720p/1080p 素材（有 ProPainter 仓库时复用 bmx-trees 帧；否则用任意视频）
mkdir -p test_videos_720p test_videos_1080p results_2k results_4k
ffmpeg -y -v error -stream_loop 1 -start_number 0 -i ../ProPainter/inputs/object_removal/bmx-trees/%05d.jpg \
  -vf "scale=1280:720:flags=lanczos,fps=24" -frames:v 100 \
  -c:v libx264 -crf 18 -pix_fmt yuv420p test_videos_720p/720p100.mp4

# 2K（单卡）
[ -f configs_3b/main_2k.yaml ] && cp configs_3b/main_2k.yaml configs_3b/main.yaml
torchrun --nproc-per-node 1 --master-port 29511 run_infer_3b.py \
  --video_path ./test_videos_720p --output_dir ./results_2k \
  --res_h 1440 --res_w 2560 --sp_size 1 --seed 666

# 4K（4 卡）：cp configs_3b/main_4k.yaml configs_3b/main.yaml（causal 缓存放 CPU + 上采样分片）
# torchrun --nproc-per-node 4 --master-port 29540 run_infer_3b.py \
#   --video_path ./test_videos_4k_src --output_dir ./results_4k \
#   --res_h 2160 --res_w 3840 --sp_size 4 --seed 666
# 跑完恢复：cp configs_3b/main_2k.yaml configs_3b/main.yaml
```

## 注意 / 排障
- `configs_3b/main_2k.yaml`、`main_4k.yaml` 是设备上额外准备的配置；若仓库里没有，先用默认 `main.yaml`（已做 fusedrms/fusedln 改写），4K 需按记录自行加「causal 缓存放 CPU + 上采样分片」配置。
- 权重大小不对说明下载不完整，删除后重跑 `provision.sh`。
- 详情见 `references/adaptation-record.md`。
