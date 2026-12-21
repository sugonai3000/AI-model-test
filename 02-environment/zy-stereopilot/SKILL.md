---
name: zy-stereopilot
description: 在客户现场 DCU 测试设备上为 StereoPilot（2D 转 3D 立体视频，Wan2.1 底座）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装依赖、锁定 torch 版本、下载权重并生成 BF16 推理配置时使用。
agent_created: true
---

# StereoPilot 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 StereoPilot 环境：拉镜像、建容器、过滤依赖并锁版本安装、下载 StereoPilot + Wan2.1-T2V-1.3B 权重、生成 BF16 配置。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：默认 `6af00fc63a71`（本地镜像 ID）。本地不存在时向使用者确认仓库地址，用 `IMAGE=<仓库/镜像:tag>` 传入。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` `scp` 到设备。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 可选：IMAGE=<仓库/镜像:tag> CONTAINER=zy-stereopilot
```

`provision.sh`（容器内，幂等）：
- clone `https://github.com/KlingAIResearch/StereoPilot` 并固定到提交 `ec87563542eafda33f667da3215e1f4d8b078f49` → `/workspace/StereoPilot`
- apt 安装 `ffmpeg time`
- 过滤 requirements 中 torch/torchvision 行生成 `requirements-dcu.txt`；生成 `constraints-dcu.txt`（锁定已安装的 torch / torchvision / flash-attn 版本）；`pip install -r ... -c ...`
- 下载 `KwaiVGI/StereoPilot`（`StereoPilot.safetensors`）到 `ckpt/`；`Wan-AI/Wan2.1-T2V-1.3B` 到 `ckpt/Wan2.1-T2V-1.3B`
- 基于 `toml/infer.toml` 生成 `toml/infer_dcu.toml`（`dtype` 与 `transformer_dtype` 改为 `bfloat16`）

## 验证（可选，冒烟）

```bash
docker exec -it zy-stereopilot bash
cd /workspace/StereoPilot
mkdir -p testdata
cp sample/sample1.mp4 testdata/test_832x480_81f_16fps.mp4
cp sample/sample1.txt testdata/test_832x480_81f_16fps.txt

export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"
export HIP_VISIBLE_DEVICES=0
RUN="output/test_832x480_81f_16fps_$(date +%Y%m%d_%H%M%S)"; mkdir -p "$RUN"
/usr/bin/time -v -o "$RUN/process.time.txt" \
  python -u sample.py --config toml/infer_dcu.toml \
  --input testdata/test_832x480_81f_16fps.mp4 \
  --output_folder "$RUN" --device cuda:0 2>&1 | tee "$RUN/inference.log"

OUT="$RUN/test_832x480_81f_16fps.mp4"
ffprobe -v error -select_streams v:0 -count_frames \
  -show_entries stream=codec_name,width,height,avg_frame_rate,nb_read_frames,duration \
  -of json "$OUT"
ffmpeg -v error -xerror -i "$OUT" -map 0:v:0 -f null -
python utils/stereo_video.py --left testdata/test_832x480_81f_16fps.mp4 --right "$OUT" \
  --output_dir "$RUN/stereo" --name test_832x480_81f_16fps
```

## 排障
- `pip` 解析冲突：确认 constraints-dcu.txt 已生成，不要升级容器里的 torch。
- 报 dtype 不支持：确认用的是 `toml/infer_dcu.toml`（bf16）而不是默认 `infer.toml`。
- 详情见 `references/adaptation-record.md`。
