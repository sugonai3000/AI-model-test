# zy-video-depth-anything · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 2-103 行，仅作排障与测试命令参考。

# Video-Depth-Anything
## 容器创建
镜像：6af00fc63a71

```
docker run -it \
  --name test-use \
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

## 环境部署
```shell
git clone https://github.com/DepthAnything/Video-Depth-Anything
# 修改requirements.txt文件，将torch部分注释掉
cd Video-Depth-Anything
pip install -r requirements.txt --no-deps -i https://mirrors.aliyun.com/pypi/simple/
pip install "pyparsing>=3.1" --no-deps -i https://mirrors.aliyun.com/pypi/simple/
pip install cycler --no-deps -i https://mirrors.aliyun.com/pypi/simple/
pip install kiwisolver --no-deps -i https://mirrors.aliyun.com/pypi/simple/ 
pip uninstall -y xformers
```
>为什么要写在xformers：卸载容器内预装的 xformers 0.0.23。该包为 CUDA 12.1 版 wheel，其 C 扩展依赖 `libcudart.so.12`，在当前 ROCm 环境下该库缺失，加速算子实际不可用；而模块的 Python 层仍可正常导入，易被推理代码误判为可用、至调用时中断。卸载后程序自动回退至 PyTorch 原生 attention，FP16/FP32 推理均正常。

## 下载模型
```shell
# hf原域名无法访问，改为国内镜像网站
sed -i.bak 's/huggingface\.co/hf-mirror.com/g' get_weights.sh
bash get_weights.sh
```

## 准备测试视频
### 定义变量
```shell
FF=/usr/local/lib/python3.10/dist-packages/imageio_ffmpeg/binaries/ffmpeg-linux64-v4.2.2
SRC=assets/example_videos/Tokyo-Walk_rgb.mp4
mkdir -p testdata
```

### 生成 720p / 80 帧

```bash
$FF -y -i $SRC -vf scale=1280:720:flags=lanczos -frames:v 80 \
    -c:v libx264 -crf 16 -pix_fmt yuv420p -an testdata/test_720p_80f.mp4
```
**作用**：从母版截前 80 帧，重编码成独立文件
![[Pasted image 20261127224818.png]]

### 生成 1080p / 50 帧

```bash
$FF -y -i $SRC -vf scale=1920:1080:flags=lanczos -frames:v 50 \
    -c:v libx264 -crf 16 -pix_fmt yuv420p -an testdata/test_1080p_50f.mp4
```

**作用**：截前 50 帧并上采样到 1920×1080
![[Pasted image 20261127224842.png]]

## 执行推理

### 720p / 80 帧 / vits

```bash
time PYTHONPATH=. python3 run.py \
  --input_video ./testdata/test_720p_80f.mp4 \
  --output_dir ./outputs/720p80f_vits \
  --encoder vits --max_res 1280 --max_len 80 --save_npz
```

**作用**：用最小的 vits 模型跑 720p 那档(max_res 1280为1280×720)

![[Pasted image 20261127225443.png]]

![[Pasted image 20261127225702.png]]
>注意视频画质为高清（1280×720），且5s
### 1080p / 50 帧 / vits

```bash
time PYTHONPATH=. python3 run.py \
  --input_video ./testdata/test_1080p_50f.mp4 \
  --output_dir ./outputs/1080p50f_vits \
  --encoder vits --max_res 1920 --max_len 50 --save_npz
```

**作用**：跑 1080p 那档，`--max_res 1920` (max_res 1920为1920×1080)
![[Pasted image 20261127230203.png]]

![[Pasted image 20261127230449.png]]
>注意视频画质为超清（1920×1080），且3s
