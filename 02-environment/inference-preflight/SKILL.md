---
name: inference-preflight
description: 推理环境预检。适用于Docker、Kubernetes、脚本目录、权重、通信、端口、卡资源。
---

# 推理环境预检

按授权范围逐项检查。Docker 与 K8s 二选一，目录检查仅用于对应 Docker 布局。启动前查端口，运行中仅核对归属。按节点分别列出异常、未采集及通过项。

## 操作与判定

按节点核对计划与观测值。Docker 比较容器镜像 ID、挂载和运行状态，K8s 核对 context、namespace、Pod Ready 和重启次数。检查计划 IB 端口是否 ACTIVE，记录每卡显存与结温。在部署前检查目标端口是否已监听。

在模型容器中运行 python3 weights.py "$MODEL_DIR" 检查 safetensors 索引及分片可读性。单文件模型跳过该检查。输出通过、异常、未采集及不适用清单。
