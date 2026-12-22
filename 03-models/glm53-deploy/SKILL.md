---
name: glm53-deploy
description: 部署和巡检 GLM-5.3 的 Docker FP8、Kubernetes PD 和 W4A8 3P1D 服务，按权重与编排方式选择入口。
---

# GLM-5.3 多机 PD 分离

## 按量化和已有资源选择 GLM-5.3 入口

- **执行前**　W4A8 3P1D 先核对已有 11 个 Pod 与角色表。FP8 按 Docker 或 Kubernetes 选择入口，分别核对实际拓扑。
- **异常处理**　Pod 名称变化时重新核对 IP、角色和容器。日志仍在读权重时继续观察。共享服务巡检用 verify.sh --no-flush（仅 FP8 Kubernetes）。
- **验收与交付**　W4A8 保留拓扑、派发结果和 validate_service.py 输出。FP8 核对各组和 Router 注册，单独报告端到端验证状态。


W4A8 优先用已有 Pod 的 3P1D 自动编排，必须通过专用验收。FP8 按运行环境选择 Docker 3P1D 或 Kubernetes 2P1D 示例。

收到部署请求后，读取本目录的 manifest.yaml 和 `common/deployment.md`（源码仓库用 `../../common/deployment.md`），按下方方案自行完成检查、配置、启动与验收。仅在现场信息不足时集中询问。

**W4A8 3P1D 见下方快速部署。** FP8 使用 GLM-5.3-Channel-FP8-w8a8-1015 · SGLang 0.5.18 · glm5.3_v1111 · [版本与配置](references/compatibility.md)

以下数值来自随包脚本。先核对资源归属和已有服务，仅在获得授权后创建容器、启停进程或发送测试请求。

## W4A8 3P1D 快速部署

收到 GLM-5.3 W4A8 任务后直接进入 w4a8 目录，阅读 [部署要求](w4a8/README.md)。不要走 FP8 或 2P1D 路径。控制端用 Python 3.10+ 标准库及已登录的 kubectl。无需下载其余 Skill。

1. 先执行 `python3 deploy.py plan --offline --config topology.example.json`。从任务说明、已分配作业和 kubectl 只读信息核对 context、namespace、专用空闲 Pod 及 rank 顺序。每个 P 两个 Pod，D 四个，每 Pod 四卡，另需一个 Router Pod。缺分配信息时一次列出缺项，不能凭空闲状态占用他人资源。
2. 若已有 topology.json，直接核对后复用。否则替换以下示例名，按 rank 从 0 开始排列。单容器自动识别，多容器传 pod:container。脚本自动固定节点和实际镜像 ID，不覆盖已有文件。对照可信镜像来源检查运行环境。

~~~bash
python3 configure.py --context CONTEXT --namespace NAMESPACE \
  --p0 pre0-0 pre0-1 --p1 pre1-0 pre1-1 --p2 pre2-0 pre2-1 \
  --d0 dec0 dec1 dec2 dec3 --router router0
python3 deploy.py plan
python3 deploy.py preflight
~~~

3. 默认权重 /public/ai_data/model/GLM-5.3-Channel-INT4-w4a8。路径变化用 --model-path，网口变化用 --interface。仅在权重版本核准后通过 --config-sha256 指定对应指纹。要求 shca_0 至 shca_4，镜像须具备历史定制依赖。编排器自动发送 launch 下脚本，无需手工拷入各 Pod。assets 是另一套优化参考，勿混用。
4. 已获启动授权且预检通过后执行 `python3 deploy.py start --yes`，持续跟踪到结束。记录 RUN_ID。只有看到 3P1D_READY 才报告成功，输出入口、四个后端地址和验收结果。失败后保留 runs 目录，用 `python3 deploy.py logs --run RUN_ID --slot p0-r0` 等定位，不重复拉起。复核用 `python3 deploy.py verify --run RUN_ID`。不要上传现场拓扑和日志。

## 选择启动入口

| 目录 | 适用场景 | 入口 |
|---|---|---|
| [fp8/docker](fp8/docker/scripts/start_all.sh) | Docker 多机 FP8，按节点表组织 P 和 D | 准备配置后创建容器并启动 |
| [fp8/k8s](fp8/k8s/scripts/setup.sh) | Kubernetes FP8 2P1D 示例 | 先生成工作目录，再在其中运行 up.sh |
| [w4a8](w4a8/README.md) | Kubernetes W4A8 3P1D | configure.py 和 deploy.py |

P 负责处理输入，D 负责逐步生成输出。先按权重和可用节点选方案。需要比较拓扑时固定输入输出长度、缓存命中率和并发，同时记录首 token 延迟、单卡吞吐及总吞吐。

## Docker FP8

从本 Skill 根目录执行。所有节点需能通过 SSH 访问，工作目录按同一路径挂入容器。已有配置先备份，以下命令不会覆盖现有文件。

~~~bash
cd fp8/docker
cp -n assets/cluster.env.example cluster.env
cp -n assets/nodes.example.tsv nodes.tsv
~~~

1. 编辑 [集群配置](fp8/docker/assets/cluster.env.example) 的副本。替换账号占位符，核对 IMAGE、IMAGE_TAR、CONTAINER、MODEL_PATH 和 MODEL_MOUNT_SOURCE。逐机确认权重分片、镜像、MPI 库及 NUMA 映射。
2. 按 [节点表](fp8/docker/assets/nodes.example.tsv) 保留制表符，依次填写主机、角色、实例号、RDMA 地址和 HTTP 地址。同一实例内核对节点顺序。示例 P 为 TP8、EP8、CP8，D 为 TP16、DP16、EP16。按每机四卡计算，每个 P 占两台，每个 D 占四台。
3. 核对 NCCL_SOCKET_IFNAME、NCCL_IB_DEVICES、NCCL_IB_HCA。检查后端 8000、握手 8998、组内初始化 5123 和 Router 30000 端口是否冲突。以上均为模板值。
4. 在 fp8/docker 目录按阶段执行。每一步核对日志和返回值，失败即停。

~~~bash
bash scripts/create_containers.sh
bash scripts/start_all.sh
bash scripts/verify_service.sh
~~~

启动器等待后端，随后创建 Router。即使打印了入口地址，也要核对 Router 的 /health、各组注册数量及一次真实生成。需要工具调用时再运行 [工具调用检查](fp8/docker/scripts/verify_tool_call.sh)。长上下文压测单独授权。

## Kubernetes 和 W4A8

- FP8 Kubernetes 先阅读 fp8/k8s/scripts/setup.sh 的节点、命名空间和工作目录配置，运行生成步骤后在生成目录执行 `bash up.sh --dry-run` 检查 Pod。确认八个 Pod 就绪后用 `bash up.sh` 开启前缀缓存，或用 `bash up.sh --nopc` 关闭。已禁用 --force 和按名称批量停止。先摘流，再通过平台按作业 ID 停止。
- W4A8 使用上方快速部署流程。

## 排障

后端未就绪先看各 rank 的首个异常和通信网卡。后端正常但 Router 不通时查启动器输出的日志目录及 router.out，逐个比对注册 IP 与 HTTP 端口。高并发停滞时先保存 P、D 两端同一时段的日志，暂停加压。回退前核对停止脚本匹配范围和容器归属。
## 随包权重检查

独立包解压后在技能目录执行 `python common/check_weights.py /path/to/model.safetensors.index.json`。源码版从仓库根目录执行同一命令。仅适用于提供分片索引的权重。
