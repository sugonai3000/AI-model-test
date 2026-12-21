---
name: zy-sam2
description: 在客户现场 DCU 测试设备上为 SAM2（视频分割/追踪）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内编译 SAM2 扩展、安装依赖并下载 sam2.1_hiera_large 权重时使用。
agent_created: true
---

# SAM2 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 SAM2 环境：拉镜像、建容器、安装依赖、编译扩展、下载权重。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：记录只给了容器名 `sam2`，未写镜像。默认镜像为空：若设备上已有 `sam2` 容器会直接复用并自动识别其镜像；否则必须向使用者索取镜像名，用 `IMAGE=<仓库/镜像:tag>` 传入（可用 `docker inspect -f '{{.Config.Image}}' sam2` 查现有容器镜像）。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` `scp` 到设备。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 镜像不在本机时：
WORK_DIR=/path/to/work IMAGE=<仓库/镜像:tag> CONTAINER=zy-sam2 bash <技能目录>/scripts/bootstrap.sh
```

`provision.sh`（容器内，幂等）：
- 仓库定位：`/workspace/sam2` 或旧布局 `/workspace/sam2/sam2` 已存在则复用，否则 `git clone https://github.com/facebookresearch/sam2.git`
- 安装 `hydra-core iopath imageio-ffmpeg modelscope`；`SAM2_BUILD_CUDA=0 pip install -e . --no-deps --no-build-isolation`
- 编译扩展：`SAM2_BUILD_CUDA=1 SAM2_BUILD_ALLOW_ERRORS=0 python3 setup.py build_ext --inplace`（已存在 `_C*.so` 则跳过）
- 下载 `sam2.1_hiera_large.pt` 到 `checkpoints/`（dl.fbaipublicfiles.com）

## 验证（可选，冒烟）

```bash
docker exec -it zy-sam2 bash
cd <仓库目录，如 /workspace/sam2>
python3 -c "
import torch
from sam2.build_sam import build_sam2_video_predictor
p = build_sam2_video_predictor('configs/sam2.1/sam2.1_hiera_l.yaml', 'checkpoints/sam2.1_hiera_large.pt', device='cuda')
print('SAM2 loaded, cuda:', torch.cuda.is_available())
"
```

记录中的测试跑的是设备自备脚本 `run_sam2_video.py`（不在官方仓库），用法：

```bash
python3 run_sam2_video.py \
  --video /workspace/.../1080p97.mp4 \
  --outdir ./run_1080p97 \
  --point 1035,500 --point2 1084,532     # 去掉 --point2 即单目标
```

## 排障
- `setup.py build_ext` 失败：确认 `source /opt/dtk/env.sh`，并先完成 `pip install -e . --no-deps --no-build-isolation`。
- 权重下载中断：curl 带 `-C -` 可续传，重跑即可。
- 详情见 `references/adaptation-record.md`。
