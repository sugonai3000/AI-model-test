---
name: zy-propainter
description: 在客户现场 DCU 测试设备上为 ProPainter（视频修复/物体擦除）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装该模型依赖与三组权重时使用。
agent_created: true
---

# ProPainter 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 ProPainter 环境：拉镜像、建容器、装依赖（libGL/ffmpeg）、下载 3 个权重。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：默认 `6af00fc63a71`（本地镜像 ID）。本地不存在时向使用者确认仓库地址，用 `IMAGE=<仓库/镜像:tag>` 传入。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` `scp` 到设备。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 可选：IMAGE=<仓库/镜像:tag> CONTAINER=zy-propainter
```

`provision.sh`（容器内，幂等）：
- clone `https://github.com/sczhou/ProPainter` → `/workspace/ProPainter`
- apt 安装 `libgl1 libglib2.0-0 ffmpeg`（opencv 需要 libGL）
- 过滤 requirements.txt 中 torch/torchvision 行生成 `requirements-dcu.txt` 后 pip 安装（阿里云源）
- pip 安装 modelscope；下载 `Fluchw/propainter` 的 `ProPainter.pth`、`recurrent_flow_completion.pth`、`raft-things.pth` 到 `weights/`

## 验证（可选，冒烟）

```bash
docker exec -it zy-propainter bash
cd /workspace/ProPainter
mkdir -p testdata/720p80_frames testdata/720p80_mask

ffmpeg -y -v error -start_number 0 -i inputs/object_removal/bmx-trees/%05d.jpg \
  -vf "scale=1280:720:flags=lanczos" -frames:v 80 -start_number 0 testdata/720p80_frames/%05d.png
ffmpeg -y -v error -start_number 0 -i inputs/object_removal/bmx-trees_mask/%05d.png \
  -vf "scale=1280:720:flags=neighbor" -frames:v 80 -start_number 0 testdata/720p80_mask/%05d.png

time python inference_propainter.py \
  --video testdata/720p80_frames --mask testdata/720p80_mask \
  --save_fps 24 --output results
```

1080p/50 帧同法：scale 改 `1920:1080`、`-frames:v 50`，目录换 `1080p50_*`。

## 排障
- `ImportError: libGL.so.1`：`apt-get install -y libgl1 libglib2.0-0`（provision 已装）。
- 仓库 `inputs/object_removal/bmx-trees` 随仓库提供，若缺失则用自备视频转帧序列。
- 详情见 `references/adaptation-record.md`。
