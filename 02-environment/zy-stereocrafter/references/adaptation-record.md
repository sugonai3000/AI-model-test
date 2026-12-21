# zy-stereocrafter · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 884-1197 行，仅作排障与测试命令参考。

# StereoCrafter
## 环境部署
```
docker run -it \
  --name StereoCrafter \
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

### 环境安装
```shell
source /opt/dtk/env.sh
cd /workspace/zy_ws

git clone --recursive https://github.com/TencentARC/StereoCrafter.git
cd StereoCrafter

# 安装依赖
apt-get update
apt-get install -y --no-install-recommends ffmpeg build-essential

sed -E '/^(torch|torchvision|xformers)([<>=!~]|$)/d' requirements.txt > requirements-dcu.txt

# 锁定已有硬件相关包，并限制 NumPy 版本
python3 - <<'PY'
import importlib.metadata as metadata

with open('constraints-dcu.txt', 'w') as output:
    for name in ['torch', 'torchvision', 'flash-attn']:
        output.write(f'{name}=={metadata.version(name)}\n')
    output.write('numpy<2\n')
PY

```

安装
```shell
python3 -m pip install \
  -r requirements-dcu.txt \
  -c constraints-dcu.txt \
  imageio imageio-ffmpeg ftfy einops ninja \
  -i https://mirrors.aliyun.com/pypi/simple/
```

适配并编译 Forward-Warp
```shell
cd /workspace/zy_ws/StereoCrafter/dependency/Forward-Warp/Forward_Warp/cuda

cp -n forward_warp_cuda_kernel.cu forward_warp_cuda_kernel.cu.bak
cp -n forward_warp.h forward_warp.h.bak

sed -i \
  -e 's@#include <THC/THCAtomics.cuh>@#include <ATen/cuda/Atomic.cuh>@' \
  -e 's/\.type(),/.scalar_type(),/g' \
  -e 's/\.data</.data_ptr</g' \
  forward_warp_cuda_kernel.cu

sed -i \
  's/const int CUDA_NUM_THREADS = 1024;/const int CUDA_NUM_THREADS = 256;/' \
  forward_warp.h
```

编译拓展并安装python包
```shell
source /opt/dtk/env.sh
python3 -m pip uninstall -y kernels
python3 -m pip uninstall -y peft

export PYTORCH_ROCM_ARCH=gfx938
export MAX_JOBS=2

cd /workspace/zy_ws/StereoCrafter/dependency/Forward-Warp

python3 -m pip install \
  --no-build-isolation --no-deps ./Forward_Warp/cuda

python3 -m pip install \
  --no-build-isolation --no-deps .
```


## 下载权重
### SVD 权重

下载需要的配置、图像编码器和 VAE：

```shell
cd /workspace/zy_ws/StereoCrafter
mkdir -p weights

modelscope download \
  stabilityai/stable-video-diffusion-img2vid-xt-1-1 \
  model_index.json \
  scheduler/scheduler_config.json \
  feature_extractor/preprocessor_config.json \
  image_encoder/config.json \
  image_encoder/model.fp16.safetensors \
  vae/config.json \
  vae/diffusion_pytorch_model.fp16.safetensors \
  --local-dir ./weights/stable-video-diffusion-img2vid-xt-1-1
```

### DepthCrafter 权重

```
modelscope download AI-ModelScope/DepthCrafter \
  config.json \
  diffusion_pytorch_model.safetensors \
  --local-dir ./weights/DepthCrafter
```

### StereoCrafter 权重

注意下载到 `unet_diffusers` 子目录，匹配官方代码的加载路径：

```
modelscope download TencentARC/StereoCrafter \
  config.json \
  diffusion_pytorch_model.safetensors \
  --local-dir ./weights/StereoCrafter/unet_diffusers
```

## 修改视频写入接口与分组参数

当前版本的 torchvision 没有 `write_video`，使用 imageio 替代。同时将深度阶段的默认分组也设为 **23 帧、3 帧重叠**；深度阶段默认就是 8 步
```
cd /workspace/zy_ws/StereoCrafter

cp -n depth_splatting_inference.py depth_splatting_inference.py.bak
```

```shell
python3 - <<'PY'
from pathlib import Path

path = Path('depth_splatting_inference.py')
source = path.read_text()

source = source.replace(
    'from torchvision.io import write_video',
    '''import imageio.v2 as imageio

def write_video(filename, video_array, fps, video_codec="h264", options=None):
    imageio.mimwrite(
        filename, np.clip(video_array, 0, 255).astype(np.uint8),
        fps=fps, codec="libx264",
        ffmpeg_params=["-crf", str((options or {}).get("crf", "16"))],
    )
'''
)

source = source.replace('window_size: int = 70', 'window_size: int = 23')
source = source.replace('overlap: int = 25', 'overlap: int = 3')

path.write_text(source)
PY
```

## 保留完整的 720p／1080p 输出分辨率

官方修复入口会向下裁到 128 的倍数，导致 720p 高度变成 640、1080p 高度变成 1024。
下面将其改成补边处理，生成后裁回原尺寸，以保留完整分辨率。该处理不启用空间 tiling。

```
cp -n inpainting_inference.py inpainting_inference.py.bak
```

```
python3 - <<'PY'
from pathlib import Path

path = Path('inpainting_inference.py')
source = path.read_text()

old = '''    height = height // 128 * 128
    width = width // 128 * 128
    frames = frames[:, :, 0:height, 0:width]'''

new = '''    original_height, original_width = height, width
    height = (height + 127) // 128 * 128
    width = (width + 127) // 128 * 128
    frames = torch.nn.functional.pad(
        frames, (0, width - original_width, 0, height - original_height),
        mode="replicate",
    )'''

if old not in source:
    raise SystemExit('未找到原始裁切代码，请检查是否已经修改')

source = source.replace(old, new)

old = '    frames_output = torch.cat(results, dim=0).cpu()'
new = old + '''
    frames_left = frames_left[:, :, :original_height, :original_width]
    frames_output = frames_output[:, :, :original_height, :original_width]'''

assert old in source
source = source.replace(old, new)
path.write_text(source)
PY
```

## 准备 720p／1080p 测试素材

仓库的 `camel.mp4` 已确认是 **1920×1080、90 帧、15fps**。
这里每档取 **43 帧**，正好覆盖两组：`23 + 23 - 3 = 43`。43 帧是本次建议的测试长度，不是模型要求。

```
cd /workspace/zy_ws/StereoCrafter
mkdir -p testdata outputs/720p outputs/1080p

ffmpeg -y -i source_video/camel.mp4 \
  -vf 'scale=1280:720,setsar=1' \
  -frames:v 43 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  testdata/test_720p_43f.mp4

ffmpeg -y -i source_video/camel.mp4 \
  -vf 'scale=1920:1080,setsar=1' \
  -frames:v 43 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  testdata/test_1080p_43f.mp4
```

## 执行 720p 端到端测试

先加载环境并选择一张 DCU：

```
source /opt/dtk/env.sh
cd /workspace/zy_ws/StereoCrafter

export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"
export HIP_VISIBLE_DEVICES=0
```

**第一阶段：深度估计及重投影。**

```
python3 depth_splatting_inference.py \
  --pre_trained_path ./weights/stable-video-diffusion-img2vid-xt-1-1 \
  --unet_path ./weights/DepthCrafter \
  --input_video_path ./testdata/test_720p_43f.mp4 \
  --output_video_path ./outputs/720p/test_720p_43f_splatting_results.mp4 \
  --process_length 43 \
  --batch_size 1
```
![[Pasted image 20261206094512.png]]

**第二阶段：遮挡修复，生成立体视频。**

```
python3 inpainting_inference.py \
  --pre_trained_path ./weights/stable-video-diffusion-img2vid-xt-1-1 \
  --unet_path ./weights/StereoCrafter \
  --input_video_path ./outputs/720p/test_720p_43f_splatting_results.mp4 \
  --save_dir ./outputs/720p \
  --frames_chunk 23 \
  --overlap 3 \
  --tile_num 1
```
![[Pasted image 20261206094902.png]]
结果
![[Pasted image 20261206095046.png]]
## 执行 1080p 端到端测试

**第一阶段：深度估计及重投影。**

```
python3 depth_splatting_inference.py \
  --pre_trained_path ./weights/stable-video-diffusion-img2vid-xt-1-1 \
  --unet_path ./weights/DepthCrafter \
  --input_video_path ./testdata/test_1080p_43f.mp4 \
  --output_video_path ./outputs/1080p/test_1080p_43f_splatting_results.mp4 \
  --process_length 43 \
  --batch_size 1
```
![[Pasted image 20261206095345.png]]

**第二阶段：遮挡修复，生成立体视频。**

```
python3 inpainting_inference.py \
  --pre_trained_path ./weights/stable-video-diffusion-img2vid-xt-1-1 \
  --unet_path ./weights/StereoCrafter \
  --input_video_path ./outputs/1080p/test_1080p_43f_splatting_results.mp4 \
  --save_dir ./outputs/1080p \
  --frames_chunk 23 \
  --overlap 3 \
  --tile_num 1
```
![[Pasted image 20261206100059.png]]
结果
![[Pasted image 20261206100039.png]]
参数说明：

| 测试要求      | 对应设置                                           |
| --------- | ---------------------------------------------- |
| 每组 23 帧   | `--frames_chunk 23`                            |
| 重叠 3 帧    | `--overlap 3`                                  |
| 推理 8 步    | 修复入口源码已固定 `num_inference_steps=8`；深度阶段默认也是 8 步 |
| tiling 关闭 | `--tile_num 1`，表示整幅图像作为一个区域处理                  |
