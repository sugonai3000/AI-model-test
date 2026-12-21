# zy-sam2 · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 2410-2455 行，仅作排障与测试命令参考。

# SAM2
>容器:sam2


## 部署环境
```shell
cd /workspace/zy_ws/sam2

#  装依赖
cd sam2 && SAM2_BUILD_CUDA=0 python3 -m pip install -e . --no-deps --no-build-isolation
python3 -m pip install hydra-core iopath imageio-ffmpeg
SAM2_BUILD_CUDA=1 SAM2_BUILD_ALLOW_ERRORS=0 python3 setup.py build_ext --inplace
cd ..
```

## 下载权重
```shell
mkdir -p checkpoints && cd checkpoints
curl -L -C - --retry 3 --retry-delay 5 \
  -o sam2.1_hiera_large.pt \
  https://dl.fbaipublicfiles.com/segment_anything_2/092824/sam2.1_hiera_large.pt \
  -w '\nHTTP=%{http_code} size=%{size_download} speed=%{speed_download}B/s time=%{time_total}s\n'

```
## 测试命令
```
# 跑测试
python3 run_sam2_video.py \
  --video /workspace/zy_ws/SeedVR/test_videos_1080p/1080p97.mp4 \
  --outdir /workspace/zy_ws/sam2/run_1080p97 \
  --point 1035,500 --point2 1084,532
```
![[Pasted image 20261210130926.png]]
![[Pasted image 20261210131608.png]]


```
# 单目标
python3 run_sam2_video.py \
  --video /workspace/zy_ws/SeedVR/test_videos_1080p/1080p97.mp4 \
  --outdir /workspace/zy_ws/sam2/run_single \
  --point 1035,500
```
![[Pasted image 20261210131943.png]]
![[Pasted image 20261210131925.png]]
