---
name: zy-sd3
description: 在客户现场 DCU 测试设备上为 SD3（Stable Diffusion 3 Medium 文生图）准备测试环境。当用户要求在登录的设备上拉取镜像、创建容器、在指定工作目录内安装依赖并下载 sd3-medium 权重时使用。
agent_created: true
---

# SD3 (Stable Diffusion 3 Medium) 设备环境部署

## 适用场景
在已登录的 DCU 设备上准备 SD3 环境：拉镜像、建容器、安装 ftfy、检查 diffusers/transformers 等依赖、下载 sd3-medium 权重，并放入 `sd3_gen.py` 测试脚本。

## 前置条件（必须向使用者确认）
1. **工作目录由使用者指定**：拿到宿主机绝对路径 `WORK_DIR`（挂载为容器内 `/workspace`），未给出先问。
2. **镜像**：记录只给了容器名 `sd3`，未写镜像。默认镜像为空：若设备上已有 `sd3` 容器会直接复用并自动识别其镜像；否则必须向使用者索取镜像名，用 `IMAGE=<仓库/镜像:tag>` 传入（可用 `docker inspect -f '{{.Config.Image}}' sd3` 查现有容器镜像）。
3. 在已登录的 DCU 宿主机执行；远程 SSH 时先把 `scripts/` `scp` 到设备。

## 执行

```bash
WORK_DIR=<使用者指定的工作目录> bash <技能目录>/scripts/bootstrap.sh
# 镜像不在本机时：
WORK_DIR=/path/to/work IMAGE=<仓库/镜像:tag> CONTAINER=zy-sd3 bash <技能目录>/scripts/bootstrap.sh
```

`bootstrap.sh` 在 provision 之后会把技能自带 `assets/sd3_gen.py` 拷入容器 `/workspace/sd3/sd3_gen.py`。

`provision.sh`（容器内，幂等）：
- 创建 `/workspace/sd3/models`、`/workspace/sd3/outputs`；安装 `ftfy modelscope`
- 自检 `torch / diffusers / transformers / accelerate / safetensors / sentencepiece / google.protobuf / ftfy / PIL`，缺失则报错退出
- `modelscope download --model AI-ModelScope/stable-diffusion-3-medium-diffusers --local-dir /workspace/sd3/models/sd3-medium`

## 验证（可选，冒烟）

```bash
docker exec -it zy-sd3 bash
cd /workspace/sd3

python3 sd3_gen.py \
  --prompt "A ceramic teapot on a wooden table, studio lighting, photorealistic, sharp focus, high detail" \
  --size 1024x1024 --steps 28 --guidance 7.0 --seed 42 --prefix sd3 --quiet

# 2048 档
python3 sd3_gen.py \
  --prompt "A ceramic teapot on a wooden table, studio lighting, photorealistic, sharp focus, high detail" \
  --size 2048x2048 --steps 28 --guidance 7.0 --seed 55 --prefix sd3 --quiet
```

输出图在 `/workspace/sd3/outputs/`，日志会打印 E2E 秒数、峰值显存、文件大小。

## 排障
- 依赖自检报缺包：先看是否镜像本身不全，再按需 `pip install <包> -i https://mirrors.aliyun.com/pypi/simple/`。
- 权重目录大，下载中断后重跑 `provision.sh` 会续传。
- 详情见 `references/adaptation-record.md`。
