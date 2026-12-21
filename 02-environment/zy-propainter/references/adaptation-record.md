# zy-propainter · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 336-449 行，仅作排障与测试命令参考。

# ProPainter
```
docker run -it \
  --name test-use-2 \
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

## 部署环境
```shell
cd /workspace
git clone https://github.com/sczhou/ProPainter.git
cd ProPainter

# 修改requirements.txt，删除torch相关内容
vi requirements.txt

pip install -r requirements.txt -i https://mirrors.aliyun.com/pypi/simple/

# opencv 需要 libGL
apt-get update -qq && apt-get install -y -qq --no-install-recommends libgl1 libglib2.0-0
apt-get install -y -qq --no-install-recommends ffmpeg

```

## 下载权重
```shell
pip install modelscope -i https://mirrors.aliyun.com/pypi/simple/
mkdir -p weights

# 推理必需的三个权重，用魔塔下载
modelscope download Fluchw/propainter \
  ProPainter.pth \
  recurrent_flow_completion.pth \
  raft-things.pth \
  --local-dir weights
```

## 创建素材
```shell
# 素材（720p/80 帧、1080p/50 帧）
mkdir -p testdata/720p80_frames testdata/720p80_mask \
         testdata/1080p50_frames testdata/1080p50_mask

# 720p / 80 帧
ffmpeg -y -v error -start_number 0 -i inputs/object_removal/bmx-trees/%05d.jpg \
  -vf "scale=1280:720:flags=lanczos" -frames:v 80 -start_number 0 \
  testdata/720p80_frames/%05d.png

ffmpeg -y -v error -start_number 0 -i inputs/object_removal/bmx-trees_mask/%05d.png \
  -vf "scale=1280:720:flags=neighbor" -frames:v 80 -start_number 0 \
  testdata/720p80_mask/%05d.png

# 1080p / 50 帧
ffmpeg -y -v error -start_number 0 -i inputs/object_removal/bmx-trees/%05d.jpg \
  -vf "scale=1920:1080:flags=lanczos" -frames:v 50 -start_number 0 \
  testdata/1080p50_frames/%05d.png

ffmpeg -y -v error -start_number 0 -i inputs/object_removal/bmx-trees_mask/%05d.png \
  -vf "scale=1920:1080:flags=neighbor" -frames:v 50 -start_number 0 \
  testdata/1080p50_mask/%05d.png

```

### 校验
```shell
for d in testdata/720p80_frames testdata/720p80_mask \
         testdata/1080p50_frames testdata/1080p50_mask; do
  printf "%-26s %3s 张  %s..%s  " "$d" "$(ls $d | wc -l)" "$(ls $d | head -1)" "$(ls $d | tail -1)"
  python -c "from PIL import Image;im=Image.open('$d/00000.png');print(im.size, im.mode)"
done
find testdata -type f ! -name "*.png" | head
```

![[Pasted image 20261130104553.png]]

### 推理
```shell
# 720p / 80 帧
time python inference_propainter.py \
  --video testdata/720p80_frames \
  --mask  testdata/720p80_mask \
  --save_fps 24 \
  --output results

# 1080p / 50 帧
time python inference_propainter.py \
  --video testdata/1080p50_frames \
  --mask  testdata/1080p50_mask \
  --save_fps 24 \
  --output results
```

#### 720p / 80 帧
![[Pasted image 20261130104939.png]]
![[Pasted image 20261130105136.png]]
![[Pasted image 20261130105219.png]]

#### 1080p / 50 帧
![[Pasted image 20261130105615.png]]
![[Pasted image 20261130105708.png]]
![[Pasted image 20261130105736.png]]
