---
name: inference-preflight
description: 推理环境预检。适用于Docker、Kubernetes、脚本目录、权重、通信、端口、卡资源。
---

# 推理环境预检

## 部署前检查机器是否适合当前方案

- **执行前**　按每个角色分别记录可见卡、权重挂载、镜像标识、通信网卡和端口。以容器内实际可见路径为准。
- **异常处理**　宿主机有权重而容器缺文件时先查挂载。跨机异常先核对路由和接口，再按授权做单次带宽测试。
- **验收与交付**　逐节点标记通过、阻塞或未检查。列出首个阻塞项、实际值和预期值，修复后只复查相关项。


按授权范围逐项检查。Docker 与 K8s 二选一，目录检查仅用于对应 Docker 布局。启动前查端口，运行中仅核对归属。按节点分别列出异常、未采集及通过项。

## 操作与判定

按节点核对计划与观测值。Docker 比较容器镜像 ID、挂载和运行状态，K8s 核对 context、namespace、Pod Ready 和重启次数。检查计划 IB 端口是否 ACTIVE，记录每卡显存与结温。在部署前检查目标端口是否已监听。

在模型容器中运行 python3 weights.py "$MODEL_DIR" 检查 safetensors 索引及分片可读性。单文件模型跳过该检查。输出通过、异常、未采集及不适用清单。

## 核对目标容器与资源

在控制端按现场选择一条命令，使用计划中的镜像 ID 和容器挂载点。Docker 用 Image 字段，Kubernetes 用 containerStatuses.imageID，保留完整前缀。

~~~bash
python3 target.py docker CONTAINER --image-id IMAGE_ID --mount /models
python3 target.py k8s POD --context CONTEXT --namespace NS --container CONTAINER --image-id IMAGE_ID --mount /models
~~~

退出码 0 表示状态、镜像、挂载点符合计划，1 表示不符，2 表示采集失败。重启次数需与上次记录比较。若在增长，先查上次退出原因。

在目标 Linux 环境运行 `python3 common/runtime.py inspect MODEL_DIR_NAME /models`，源码版从仓库根目录运行。模型目录名只填末级名称。核对 interfaces、rdma、devices 和 listeners，检查预定网口、卡数、空闲显存及监听冲突。容器内未安装 Docker 或 kubectl 时用控制端结果补齐。空结果和采集失败不能算通过。权重检查只核文件与索引，版本需另外核对。

按节点汇报镜像、挂载、卡占用、通信、端口、权重和缺项。此流程不创建容器，不做带宽压测。

## 通信与读取性能

- `bash measure.sh links` 列出网卡与 RDMA 链路。逐节点对照所选 HCA、端口、ACTIVE 状态。用 `ip route get "$PEER"` 核对实际出接口。
- 仅在双方授权的空闲窗口，接收端执行 `iperf3 -s -1 -B "$LOCAL_IP" -p "$PORT"`，发送端执行 `bash measure.sh tcp "$PEER" "$PORT"`。记录两端 Gbit/s、重传和方向，交换两端复测。TCP 结果不能替代 RDMA 吞吐。
- `bash measure.sh disk "$SHARD"` 只读文件前 256 MiB。记录实际字节数、耗时和缓存条件，短文件或热缓存结果不能代表磁盘持续性能。
