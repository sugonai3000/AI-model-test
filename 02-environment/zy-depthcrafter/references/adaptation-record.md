# zy-depthcrafter · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 1199-1594 行，仅作排障与测试命令参考。

# DepthCrafter
## 环境搭建
```
docker run -it \
  --name DepthCrafter \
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
cd /workspace/zy_ws

# 拉取仓库
git clone https://github.com/tencent/DepthCrafter.git
cd DepthCrafter

git checkout e5186120a71ecb56b69f9e89654198b4eadfaf60
git lfs install
git lfs pull

# 安装视频工具
apt-get update
apt-get install -y --no-install-recommends ffmpeg time

# 卸载冲突包
python3 -m pip uninstall -y kernels peft

# 锁定
cd /workspace/zy_ws/DepthCrafter

python3 - <<'PY'
import importlib.metadata as metadata

with open('constraints-dcu.txt', 'w') as output:
    for name in ['torch', 'torchvision', 'flash-attn']:
        output.write(f'{name}=={metadata.version(name)}\n')
    output.write('numpy<2\n')
PY

# 安装依赖
python3 -m pip install \
  'diffusers==0.35.2' \
  'transformers==4.57.3' \
  'accelerate==1.12.0' \
  'huggingface-hub==0.36.2' \
  'decord==0.6.0' \
  'fire==0.7.1' \
  'matplotlib==3.10.7' \
  'mediapy==1.2.4' \
  safetensors imageio imageio-ffmpeg \
  -c constraints-dcu.txt \
  -i https://mirrors.aliyun.com/pypi/simple/
```

源码在没有 xformers 时会捕获异常并继续运行，将随机种子函数改为从 Accelerate 导入，避免加载训练工具中的可选依赖：
```shell
cp -n depthcrafter/inference.py \
  depthcrafter/inference.py.before_seed_fix

sed -i \
  's/from diffusers.training_utils import set_seed/from accelerate.utils import set_seed/' \
  depthcrafter/inference.py
```

## 下载权重
创建目录
```shell
cd /workspace/zy_ws/DepthCrafter
mkdir -p weights
```

下载 DepthCrafter：
```shell
modelscope download AI-ModelScope/DepthCrafter \
  config.json \
  diffusion_pytorch_model.safetensors \
  --local-dir ./weights/DepthCrafter
```

下载 SVD-XT 所需组件：
```shell
modelscope download AI-ModelScope/stable-video-diffusion-img2vid-xt \
  model_index.json \
  scheduler/scheduler_config.json \
  feature_extractor/preprocessor_config.json \
  image_encoder/config.json \
  image_encoder/model.fp16.safetensors \
  vae/config.json \
  vae/diffusion_pytorch_model.fp16.safetensors \
  --local-dir ./weights/stable-video-diffusion-img2vid-xt
```

## 准备素材
测试要求没有指定帧率，这里统一采用 **24fps**
使用已上传的官方 `example_02.mp4`，原视频为 1024×576、195 帧、15fps。重采样为 24fps 后，长度足够截取 200 帧
```shell
cd /workspace/zy_ws/DepthCrafter
mkdir -p testdata

SRC=examples/example_02.mp4
```

1024×576、100 帧：
```shell
ffmpeg -y -i "$SRC" \
  -vf 'fps=24,scale=1024:576,setsar=1' \
  -frames:v 100 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  testdata/test_1024x576_100f.mp4
```

1024×576、200 帧：
```shell
ffmpeg -y -i "$SRC" \
  -vf 'fps=24,scale=1024:576,setsar=1' \
  -frames:v 200 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  testdata/test_1024x576_200f.mp4
```

1920×1080、100 帧：
```shell
ffmpeg -y -i "$SRC" \
  -vf 'fps=24,scale=1920:1080,setsar=1' \
  -frames:v 100 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  testdata/test_1920x1080_100f.mp4
```

1920×1080、200 帧：
```shell
ffmpeg -y -i "$SRC" \
  -vf 'fps=24,scale=1920:1080,setsar=1' \
  -frames:v 200 -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  testdata/test_1920x1080_200f.mp4
```

这里的 1080p 是上采样素材，适合验证运行支持；评估原生高清视频的细节质量时，应换成真实 1080p 素材。

**参数说明**

|参数|设置|
|---|---|
|使用设备|单张 DCU|
|CPU offload|`--cpu_offload None`，关闭|
|推理步数|5，采用官方默认值|
|guidance scale|1.0|
|时间窗口|110 帧|
|窗口重叠|25 帧|
|随机种子|42|
|深度数据保存|NPZ|
## 基准及高分辨率测试
载入环境边框
```
source /opt/dtk/env.sh
cd /workspace/zy_ws/DepthCrafter

export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"
export HIP_VISIBLE_DEVICES=0
```
### 测试一：1024×576、100 帧
```shell
python3 run.py \
  --video_path testdata/test_1024x576_100f.mp4 \
  --save_folder outputs/1024x576_100f \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length 100 \
  --max_res 1024 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```
![[Pasted image 20261206130937.png]]
![[Pasted image 20261206131037.png]]
![[Pasted image 20261206131057.png]]
![[Pasted image 20261206131113.png]]

### 测试二：1024×576、200 帧
```shell
python3 run.py \
  --video_path testdata/test_1024x576_200f.mp4 \
  --save_folder outputs/1024x576_200f \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length 200 \
  --max_res 1024 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```
![[Pasted image 20261206131509.png]]
![[Pasted image 20261206131537.png]]
![[Pasted image 20261206131558.png]]
![[Pasted image 20261206131624.png]]
### 测试三：1920×1080 输入、100 帧
```shell
python3 run.py \
  --video_path testdata/test_1920x1080_100f.mp4 \
  --save_folder outputs/1920x1080_100f \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length 100 \
  --max_res 1920 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```
![[Pasted image 20261206132433.png]]
![[Pasted image 20261206132528.png]]
![[Pasted image 20261206132555.png]]
![[Pasted image 20261206132724.png]]

### 测试四：1920×1080 输入、200 帧
```shell
python3 run.py \
  --video_path testdata/test_1920x1080_200f.mp4 \
  --save_folder outputs/1920x1080_200f \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length 200 \
  --max_res 1920 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```
`--max_res 1920` 必须显式指定，否则默认上限 1024 会把高分辨率素材缩小
![[Pasted image 20261206134115.png]]
![[Pasted image 20261206134204.png]]
![[Pasted image 20261206134243.png]]
![[Pasted image 20261206134302.png]]
## 极限测试
使用以下尺寸，均满足官方 64 倍数对齐
### 第一档：2048×1152
环境变量
```
source /opt/dtk/env.sh
cd /workspace/zy_ws/DepthCrafter

export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"
export HIP_VISIBLE_DEVICES=0

N=100
```
准备素材：
```
ffmpeg -y -i examples/example_02.mp4 \
  -vf 'fps=24,scale=2048:1152,setsar=1' \
  -frames:v "$N" -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  "testdata/test_2048x1152_${N}f.mp4"
```

执行推理：
```
python3 run.py \
  --video_path "testdata/test_2048x1152_${N}f.mp4" \
  --save_folder "outputs/limit_2048x1152_${N}f" \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length "$N" \
  --max_res 2048 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```
![[Pasted image 20261206140217.png]]
### 第二档：2560×1408

准备素材：
```
ffmpeg -y -i examples/example_02.mp4 \
  -vf 'fps=24,scale=2560:1408,setsar=1' \
  -frames:v "$N" -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  "testdata/test_2560x1408_${N}f.mp4"
```

执行推理：
```
python3 run.py \
  --video_path "testdata/test_2560x1408_${N}f.mp4" \
  --save_folder "outputs/limit_2560x1408_${N}f" \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length "$N" \
  --max_res 2560 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```

### 第三档：3072×1728

准备素材：
```
ffmpeg -y -i examples/example_02.mp4 \
  -vf 'fps=24,scale=3072:1728,setsar=1' \
  -frames:v "$N" -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  "testdata/test_3072x1728_${N}f.mp4"
```

执行推理：
```
python3 run.py \
  --video_path "testdata/test_3072x1728_${N}f.mp4" \
  --save_folder "outputs/limit_3072x1728_${N}f" \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length "$N" \
  --max_res 3072 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```

### 第四档：3840×2176

准备素材：
```
ffmpeg -y -i examples/example_02.mp4 \
  -vf 'fps=24,scale=3840:2176,setsar=1' \
  -frames:v "$N" -an \
  -c:v libx264 -crf 16 -pix_fmt yuv420p \
  "testdata/test_3840x2176_${N}f.mp4"
```

执行推理：
```
python3 run.py \
  --video_path "testdata/test_3840x2176_${N}f.mp4" \
  --save_folder "outputs/limit_3840x2176_${N}f" \
  --unet_path weights/DepthCrafter \
  --pre_train_path weights/stable-video-diffusion-img2vid-xt \
  --cpu_offload None \
  --process_length "$N" \
  --max_res 3840 \
  --target_fps -1 \
  --num_inference_steps 5 \
  --guidance_scale 1.0 \
  --window_size 110 \
  --overlap 25 \
  --seed 42 \
  --save_npz True
```
