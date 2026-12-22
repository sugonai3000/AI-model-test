---
name: deepseek-v41-deploy
description: 部署和巡检 DeepSeek V4.1 Flash-1017 W8A8 的 SGLang 1P1D 服务，支持 SSH 进入 Docker 容器或通过 Kubernetes 进入现有 Pod。
---

# DeepSeek V4.1 1P1D 部署

## 部署或恢复 DeepSeek V4.1 Flash-1017 的 1P1D 服务

- **执行前**　按四节点十六卡方案核对 P、D 各自的 rank、主地址和权重版本。先确认容器来自 Docker 还是 Kubernetes。
- **异常处理**　Router 可达但首个请求卡住时，按同一时间窗查 P 接收、KV 传输、D 解码。只缺一侧就绪时保留另一侧日志，避免重复启动。
- **验收与交付**　记录两组就绪状态和 Router 后端。获准发送短请求后核对模型名与非空输出，未发请求时只报告就绪状态。


选择四节点 1P1D，按已分配容器使用 Docker 或 Kubernetes，先核对已有服务。

收到部署请求后，读取本目录的 manifest.yaml 和 `common/deployment.md`（源码仓库用 `../../common/deployment.md`），按下方方案自行完成检查、配置、启动与验收。仅在现场信息不足时集中询问。

**DeepSeek-V4.1-Flash-1017-Channel-FP8-w8a8** · SGLang，现有容器提供 · [版本与配置](references/compatibility.md)

现场已完成 Docker 1P1D 部署。以下操作以仓库随附的 Flash-1017 脚本为准。现场原始启动器与随包脚本的版本一致性尚未核实。已有服务先查状态，避免重复启动。

## 选择运行环境

Docker 和 Kubernetes 共用启动器。在 config.env 中选择 Docker 用 `LAUNCHER=ssh`，Kubernetes 用 `LAUNCHER=k8s`。进入本 Skill 的 fp8/scripts 目录。先核对 config.env 和 node.conf，确保各节点的容器或 Pod 已就绪，能访问相同的脚本、权重和 DeepEP 配置。start.sh 不负责创建容器。

- Docker 部署将 LAUNCHER 改为 ssh，填写 SSH_USER 和 CONTAINER。各机容器名不同时，在 node.conf 第四列指定。核对 SSH 主机身份及 Docker 权限。
- Kubernetes 部署保留默认 LAUNCHER=k8s，核对 NS、KUBECTL 和 Pod 映射。
- node.conf 每组第一行为 rank 0。P、D 各两台，每台四卡，共四台十六卡。两组均为 TP8、EP8，D 另设 DP8。Router 入口位于 P 组首节点。
- 核对 MODEL_PATH、SOCKET_IF、IB_DEVS、IB_HCA 和 IP_PREFIX。随包默认 P/D API 端口 30014、握手端口 8998、组内初始化端口 5123、Router 端口 30001。复用现有服务时按现场值填写。

## 检查和启动

在 fp8/scripts 目录执行 `bash start.sh status` 查看已有进程与接口，再执行 `bash start.sh check`。逐节点核查权重、卡数、IB 设备及 deepep_IntraConfig.json。出现 EXEC_FAIL、model_MISSING 或资源占用冲突时停止，报告节点和缺项。

仅对已授权的新部署执行以下步骤。

1. 执行 `bash start.sh pd`。脚本先调 serve_p.sh，默认等待 30 秒让 P 占用握手端口，再调 serve_d.sh。等待时间由 P_DELAY 控制，不能据此判断服务就绪。
2. 检查 LOG_DIR 下两组日志，确认各 rank 初始化完成，两个首节点的 API 均能响应，再执行 `bash start.sh router` 调用 router.sh。
3. 执行 `bash start.sh status`，核对 Router 和模型端点。若使用一键入口 `./start.sh all`，先确保 start.sh 可执行。该入口提交 P、D 后立即启动 Router，仍须独立验收。

## 验收与故障处理

核对 Router 注册的 P、D 地址和 /v1/models 中的 MODEL_NAME。经授权从 Router 发起一条短请求，确认返回首 token 并正常结束。记录各节点角色、实际端口、缓存开关、日志位置和验证结果。

若只有单侧注册，先查对应首节点 API 与 Router 地址。若请求卡住，保留同一时间段各 rank 日志，核对握手端口和 RDMA 设备。批量 stop 已禁用。回退前先摘流，确认归属后仅停止本次部署的进程。
## 随包权重检查

独立包解压后在技能目录执行 `python common/check_weights.py /path/to/model.safetensors.index.json`。源码版从仓库根目录执行同一命令。仅适用于提供分片索引的权重。
