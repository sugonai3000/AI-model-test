# GLM-5.3 W4A8 · 3P1D 启动交接

适用于 **已有 Kubernetes Pod** 的完整 PD 分离服务。按 **2026-12-07 实际运行的 3P1D 归档**整理，不是桌面 `GLM5.3-INT4.md` 里的单节点 1P1D 示例，也不是 D-only fake 压测脚本。P/D 使用 **Mooncake 真实 KV 传输**，不注入 `SGLANG_SIMULATE_ACC_LEN` / `SGLANG_SIMULATE_ACC_METHOD`。

## 1. 交给接手 Agent 的步骤

1. 与用户确认目标 kube context、namespace、**专用且空闲**的 6 个 P Pod、4 个 D Pod、1 个 Router Pod，及其正确容器。不要靠旧 Pod 名或默认 namespace 猜，不要停止已有服务腾位置。确认是匹配的调优镜像/挂载，并且没有别的任务占用被分配的 DCU。只允许一个控制端发起此次启动。
2. 优先按 [Skill 快速部署](../SKILL.md) 运行 `configure.py` 自动生成拓扑。需要手工配置时，可复制 `topology.example.json` 成 `topology.json`，按实例和 rank 填实际值（第 3 节）。先跑 `plan` 核对，再跑 `preflight`。检查每个 rank 的设备、镜像、模型、BLAS 和预检输出；有不一致先处理，不跳过预检。
3. **只有已获得启动授权且全部预检通过**，才执行 `start --yes`；记录 `RUN_ID`。10 个 worker rank 并行派发。同一实例的 rank 共用 rank 0 的 `dist-init-addr`，不要逐个 rank 等就绪。4 个 rank 0 直连检查通过、10 个 worker 进程参数全部核实后才启动 Router。
4. 只有看到 `3P1D_READY` 才报告服务可用。记录 Router URL、run ID、4 个 worker URL 和验收结果。不要把 `DISPATCHED` 或 Router `/health` 返回 200 当成服务就绪。
5. 无 `3P1D_READY` 时先收集第 5 节日志。不要自动重跑 `start`、杀进程、删除 Pod、替换镜像、合补丁或降低验收条件。这一包不触发正式压测。

## 2. 启动布局与不应改动的参数

| 实例 | Pod 数 / rank | 每 Pod | 拓扑和分离配置 |
|---|---|---:|---|
| P0、P1、P2 | 各 2 个；rank 0、1 | 4 DCU | 每实例 8 卡，TP8、EP8、attention CP8，CP `interleave`，MegaMoE，Prefill CUDA graph 和 piecewise graph 关闭 |
| D0 | 4 个；rank 0、1、2、3 | 4 DCU | 16 卡，TP16 / EP16 / DP16，DP attention、DP LM head、DeepEP low-latency，radix cache 开启，`--cuda-graph-max-bs 32` |
| Router | 单独 1 个；无需 DCU | — | 接入 P0、P1、P2 和 D0 的 rank 0；P/D 均 round-robin，Router 最大并发配置 1024 |

- 模型 `/public/ai_data/model/GLM-5.3-Channel-INT4-w4a8`；量化 `slimquant_w4a8_marlin`；KV cache `fp8_e4m3`；模型上下文 `1048576`。`--trust-remote-code` 已保留，仅用于经确认、可信的模型目录与固定镜像。
- worker 都是 `--disaggregation-transfer-backend mooncake`、`--disaggregation-ib-device shca_0,shca_1,shca_2,shca_3,shca_4`；RCCL/Gloo 的 socket 网口历史为 `eno2`，与 IB 网卡清单不是一回事。
- 历史 TCP 端口：分布式初始化 `6000`、P bootstrap `18998`、P HTTP `32024`、D HTTP `32026`、Router HTTP `30000`。确认 rank ↔ rank、P ↔ D、Router ↔ worker 的 TCP/RDMA 路由和策略；不能只放行 Router HTTP。
- P 保留 `NCCL_IB_DISABLE=0`、`MEGAMOE_W4A8_HOST_SYNC_ROWS=1`、`MEGAMOE_W4A8_DEVICE_ROWS=0`，清除 `MEGAMOE_W4A8_NO_SCAN_SYNC`。D 保留 `DEEPEP_ENABLE_LL_LAYERED_OPT=0` 和 `--disaggregation-decode-enable-radix-cache`。
- `--extra-metric-labels` 逐 rank 生成：`cluster`/`task_group` 同一次部署共享，`task_id`/`service_instance` 按 P0/P1/P2/D0 区分，`role` 对应 prefill/decode，`node` 取该 rank 实际节点名或显式别名，`start_time` 为本次部署的上海时间。Router 不带 worker 标签。

## 3. 前置依赖及拓扑填写

- **控制端**：Linux 跳板机或可运行 `kubectl` 的管理机，Python 3.8+，已配置对应 kube context 及 `get pods`、`pods/exec` 权限。启动器不接收或保存 SSH 口令、kube 凭据。不依赖控制端 Python 第三方包。
- **Pod**：必须已经创建，目标容器在运行。不部署 Kubernetes YAML；不要求容器 Readiness 已通过（有些探针会等模型）。容器需有 Python 3、Bash；worker 有 `ip`、可用的 HIP/PyTorch、4 张可见卡、5 张 RDMA 设备。应使用 10 个不同的 worker 节点，Router 可与 worker 共节点。Pod 内有可写运行目录；默认 `/tmp/glm53-3p1d`，若要在 Pod 重建后留存日志，配置持久可写卷并为每个 Pod 提供独立的写入视图/子目录，**不要让多个 Pod 向同一个 run 目录写 `service.log`**。
- **镜像与优化项**：需要与历史环境兼容的 SGLang fork / SGLang Router、DTK/ROCm/HIP、RCCL、Mooncake、MegaMoE/DeepEP、ROCSHMEM、LightOp、`hcu_w4a8_ext` 等。`launch/*.sh` 只打开和配置优化，不负责安装优化；包不包含镜像、权重、二进制、补丁。需要保留实际镜像 digest、运行时挂载和补丁版本；历史精确 imageID 及补丁指纹未从现存 Pod 核实，不能仅凭脚本声称性能可完全复现。`plan`/`resolved.json` 会记录本次实际镜像及 imageID；建议在填配置时按已确认内容填写每个 `expected_image_id`（和 Kubernetes `status.containerStatuses[].imageID` 完全相同）。若有运行时 overlay，也应单独记录其源与版本。
- **挂载**：所有 worker 使用相同模型目录与配置指纹。脚本预检校验 `config.json` SHA-256（模板取历史值）和至少一个可读 safetensors 分片；这不是全量权重校验。P/D 均使用 `/opt/glm53/blas/lib/hipblaslt/library_gfx938`、`/opt/glm53/tuning/accepted.config`、`/opt/glm53/tuning/rocblas/library_gpu6`。P 另使用 `/opt/hyhal/lib/libhsa-runtime64.so.1`。预检记录 `accepted.config` 与 `server_args.py` 的 SHA-256，并检查部分关键能力；不等同于所有优化都已合入或所有依赖都能加载。
- **配置**：`groups.p0/p1/p2/d0/router` 内每个数组的**顺序就是 rank**。填 `pod`、`container`；`address` 留空用当前 `status.podIP`，也可填经核实的通信 IPv4。worker 的通信 IPv4 必须实际在相应 Pod 的 `socket_interface` 上。网口如不一致，可给对应 Pod 单独填 `socket_interface`。可选 `expected_node` 固定 Kubernetes 节点，`metric_node` 填指标别名，否则用 Kubernetes `spec.nodeName`。修改 `cluster` 和 `task_group_prefix` 以便平台识别本次任务。

在管理机查看实际映射示例（先替换 `CTX`、`NS`）：

```bash
kubectl --context "$CTX" -n "$NS" get pods -o wide
kubectl --context "$CTX" -n "$NS" get pod POD -o jsonpath='{.spec.containers[*].name}{"\n"}{.status.containerStatuses[*].imageID}{"\n"}'
```

## 4. 执行命令

从解压后的目录执行，Windows 控制端可将 `python3` 换成实际 Python 入口。`plan` 默认不写 Pod；在线 `plan` 只查 K8s 状态；`preflight` 会进目标容器查询环境/设备并短暂测试端口能否绑定，不启动服务，不占住端口。

```bash
# 可先用模板做纯离线预览，无 kubectl 请求。192.0.2.x 仅是示例地址。
python3 deploy.py plan --offline --config topology.example.json
cp topology.example.json topology.json
# 编辑 topology.json，填当前 Pod、容器、节点/网络和镜像对应关系。
python3 deploy.py plan --config topology.json
python3 deploy.py preflight --config topology.json

# 已确认启动授权、11 个 Pod 专用于本次部署且预检全部通过：
python3 deploy.py start --config topology.json --yes
```

`start` 会重做预检，确认 Pod/容器身份未变后再派发；worker 等待默认 2400 秒，Router 就绪等待默认 600 秒，可在确知冷启动更久时传 `--worker-wait` / `--router-wait`。派发指代启动命令已发出，不等于进程已经启动完成。

最终验收：

1. 在 Router Pod 内直连四个 rank 0：`/health`、`/server_info`、P bootstrap TCP。检查真实 Mooncake、IB、角色、并行度及 D radix cache；再核验 10 个活跃启动进程的 rank、地址、模型和标签参数。
2. Router `/health` 返回 200，且 `/workers` **恰好 3 P + 1 D**，地址、角色、模型与计划匹配，全部健康。
3. Router `/generate` 完成一次真实流式短请求：有文本和输出 token，有成功结束原因，并读到 SSE `[DONE]`。Router 200 或短请求完成均不能证明长上下文/高并发通过。首次正式压测前可另外按需求从实际压测机做一轮小规模 KV 传输验证。
4. 四个 rank 0 的 `/metrics` 都能找到包含全部标签的指标。全部成功后输出 `3P1D_READY <Router URL>`；还要确认实际压测机能访问此 Router URL，然后再单独运行 `GLM53_tier_mean_SLO_benchmark.zip`（若两包一起交接），不要把压测附在启动脚本中。

## 5. 复核与排障

```bash
# 把 RUN 替换成 start 输出的 RUN_ID（不是 PID）。
RUN=pd-YYYYMMDD_HHMMSS-xxxxxxxx
python3 deploy.py verify --run "$RUN"
python3 deploy.py logs --run "$RUN" --slot p1-r0 --lines 200
python3 deploy.py logs --run "$RUN" --slot p1-r1 --lines 200
python3 deploy.py logs --run "$RUN" --slot d0-r2 --lines 200
python3 deploy.py logs --run "$RUN" --slot router-r0 --lines 200
```

- 控制端 `runs/<RUN>/` 有 `resolved.json`（包括实际镜像、Pod UID、容器 ID、IP、标签）以及 `preflight-*`、`launch-*`、`argv-*`、`verify-*` 日志。各 Pod 内 `<pod_run_base>/<RUN>/service.log` 记录模型/Router 日志；`launcher.pid` 仅用于定位，不应单独作为终止进程的依据。Pod 重建前应保存所需日志。
- 启动过程中 Pod 重建、重启，或某个 rank 超时/崩溃：按实例收齐各 rank 日志，核对模型挂载、镜像、绑卡、socket/IB 和端口。半拉起的 rank **不会自动停**。不要直接再跑 `start --yes`；先由具备操作授权的负责人确认并清理本次部署，或重建专用 Pod 后重新预检。
- Router `/health` 200 但 `/workers` 中某个 P 不健康、或流式返回 `KVTransferError`：不要压测。查看该 P 的两份日志、D 的四份日志和 Router 日志。12 月 7 日部署后曾在 P1 日志中看到 `HSA_STATUS_ERROR_ILLEGAL_INSTRUCTION`（这是故障现象，不是硬件或补丁归因）；所以不能只看 Router 存活。不要拿旧 PID、旧 rank、旧地址去重启或清进程。
- 本包不假定同一镜像就等于同一运行时。若要比较性能，另记录固件/驱动、GPU/NUMA 与网卡映射、挂载/overlay、模型文件版本、RDMA 健康和压测流量参数。

## 6. 文件与验证范围

`launch/prefill.sh`、`launch/decode.sh`、`launch/router.sh` 是角色启动脚本；`deploy.py` 负责拓扑和编排；`pod_action.py` 执行容器内预检、派发和进程核验；`validate_service.py` 负责 HTTP/SSE 验收。脚本通过 `kubectl exec` 投递，无需手工在 11 个 Pod 上复制代码，也不依赖共享脚本卷。

来源：内部 `pd3p1d_20261207_metrics` 中的实际 P/D/Router 启动脚本、各 rank 的 argv 验收记录与 `/metrics` 验收，以及 `pd3p1d_20261207_1648_v2` 的预检。保留原始调优参数，抽出分布式端口、Router 地址和标签，去掉 D-only 模拟 accept-length 分支。未用桌面 1P1D 参数覆盖实际 3P1D 配置。

原始归档脚本 SHA-256（非本包改写后的校验值）：

- `pd1207_p.sh`: `6089e92b247cdeb13a7285e18f2e4c209d2762efe64797a6d2caf6c9dd105f6a`
- `pd1207_d.sh`: `3a1c7d26a24a2218afe16fdb37c00bbb16a09018352bf3240b73ae146735c7af`
- `pd1207_route.sh`: `663f73c0ff24468758b19ce153f1ae282d41e7a4767ed41544e8dfbb3addfa00`

本包交付前做了 `bash -n`、11 Pod 拓扑的离线预览，以及启动顺序、异常时不启动 Router、worker 少一实例不通过、SSE 中断不通过等模拟测试：`python3 -m unittest -v test_delivery`。**没有使用本包在新 Pod 上实际起服务或压测**。
