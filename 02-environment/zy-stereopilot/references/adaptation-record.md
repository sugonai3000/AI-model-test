# zy-stereopilot · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 711-882 行，仅作排障与测试命令参考。

# StereoPilot
## 环境创建
```
docker run -it \
  --name StereoPilot \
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
git clone https://github.com/KlingAIResearch/StereoPilot.git
cd StereoPilot
git checkout ec87563542eafda33f667da3215e1f4d8b078f49

apt-get update
apt-get install -y --no-install-recommends  ffmpeg time

cd /workspace/zy_ws/StereoPilot

# 过滤官方依赖中的 torch、torchvision
sed -E '/^[[:space:]]*(torch|torchvision)[[:space:]<>=!~]/d' \
  requirements.txt > requirements-dcu.txt
```

记录硬件相关包版本，约束安装过程
```shell
python - <<'PY'
import importlib.metadata as metadata

with open('constraints-dcu.txt', 'w') as output:
    for name in ['torch', 'torchvision', 'flash-attn']:
        output.write(f'{name}=={metadata.version(name)}\n')
PY
```

安装依赖
```shell
python -m pip install \
  -r requirements-dcu.txt \
  -c constraints-dcu.txt \
  -i https://mirrors.aliyun.com/pypi/simple/
```

## 权重下载
```shell
cd /workspace/zy_ws/StereoPilot
mkdir -p ckpt

# StereoPilot 主模型
modelscope download KwaiVGI/StereoPilot \
  StereoPilot.safetensors \
  --local-dir ./ckpt

# Wan2.1 底座，包含配置、VAE、T5 和分词器
modelscope download Wan-AI/Wan2.1-T2V-1.3B \
  --local-dir ./ckpt/Wan2.1-T2V-1.3B
```

### 配置BF16推理
```shell
python - <<'PY'
import toml

config = toml.load('toml/infer.toml')
config['model']['dtype'] = 'bfloat16'
config['model']['transformer_dtype'] = 'bfloat16'

with open('toml/infer_dcu.toml', 'w') as output:
    toml.dump(config, output)
PY

cat toml/infer_dcu.toml
```

### 准备测试视频
```shell
mkdir -p testdata

cp sample/sample1.mp4 testdata/test_832x480_81f_16fps.mp4
cp sample/sample1.txt testdata/test_832x480_81f_16fps.txt
```

### 验证输入规格
```shell
ffprobe -v error -select_streams v:0 -count_frames \
  -show_entries stream=width,height,avg_frame_rate,nb_read_frames,duration \
  -of json testdata/test_832x480_81f_16fps.mp4
```
![[Pasted image 20261206003624.png]]

### 执行推理
加载环境变量
```shell
export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"
export HIP_VISIBLE_DEVICES=0
```

生成一个具有视差的新视角视频
```shell
# 生成一个具有视差的新视角视频
set -o pipefail

RUN="output/test_832x480_81f_16fps_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$RUN"

/usr/bin/time -v -o "$RUN/process.time.txt" \
  python -u sample.py \
  --config toml/infer_dcu.toml \
  --input testdata/test_832x480_81f_16fps.mp4 \
  --output_folder "$RUN" \
  --device cuda:0 \
  2>&1 | tee "$RUN/inference.log"
```

![[Pasted image 20261206004901.png]]

验证输出正常
```shell
OUT="$RUN/test_832x480_81f_16fps.mp4"

# 检查文件存在且非空
test -s "$OUT"

# 检查分辨率、实际帧数、帧率和编码
ffprobe -v error -select_streams v:0 -count_frames \
  -show_entries stream=codec_name,width,height,avg_frame_rate,nb_read_frames,duration \
  -of json "$OUT" | tee "$RUN/ffprobe.json"

# 全片解码，检查视频是否损坏
ffmpeg -v error -xerror -i "$OUT" -map 0:v:0 -f null -
```
![[Pasted image 20261206005149.png]]

抽取画面检查
```shell
mkdir -p "$RUN/check_frames"

ffmpeg -y -i "$OUT" \
  -vf "select='eq(n,0)+eq(n,20)+eq(n,40)+eq(n,60)+eq(n,80)'" \
  -vsync 0 "$RUN/check_frames/%02d.png"
```
![[Pasted image 20261206005210.png]]

生成左右并排和红青立体预览
```shell
python utils/stereo_video.py \
  --left testdata/test_832x480_81f_16fps.mp4 \
  --right "$OUT" \
  --output_dir "$RUN/stereo" \
  --name test_832x480_81f_16fps
```
![[Pasted image 20261206005232.png]]

**anaglyph**
![[Pasted image 20261206005353.png]]

**sbs**
![[Pasted image 20261206005413.png]]
