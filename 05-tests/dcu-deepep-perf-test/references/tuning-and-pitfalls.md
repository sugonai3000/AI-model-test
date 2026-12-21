# DeepEP 调参、环境差异与踩坑（来自同项目另两处 DeepEP 资料）

> 来源：
> - `D:\sugon\超节点-仪电\仪电-测试报告及测试输出\deepep-1204\`（仪电 10 节点 × 4 卡，acb 方式；含 `RCCL-shca-问题单.md`）
> - `D:\sugon\deepep性能测试_2\deepep性能测试.md`（DAS supernode wheel 方式、官方压测手册、常见报错、历史压测记录）
> - 港大浦东报告 v1.0 见 `report-v1.0.md`（本技能主流程）
> 两套环境的网卡与参数口径不同，不要混用。

---

## 一、两套网络/参数口径对照

| 项 | 港大浦东报告 v1.0（主流程） | 仪电 deepep-1204（acb 方式） | DAS supernode 手册（deepep性能测试_2） |
|---|---|---|---|
| 规模 | p4c8、p4c9 两节点 × 4 卡 = 8 卡 | p1c2~p1c9（1.2.3.4~120），8 节点 × 4 卡 = 32 卡 | 超节点 16 卡/32 卡/40 卡环境 |
| 通信网卡 | `eno2`（1.2.3.4/22），NCCL/GLOO 都走 eno2，`NCCL_IB_DISABLE=1` | 控制面 `eno1`（172.20.2.x），数据面 `ibp225s0`（11.16.100.x），`NCCL_IB_DISABLE=1`；shca verbs 不可用 | 32/40 卡用 `em2`；16 卡单机用 `em2`；2 节点脚本曾用 `enp23s0u2`/`enp23s0u2c2` |
| 参数口径 | 4096/128 tokens，hidden 7168，top-8，256 experts，FP8 dispatch + BF16 combine | hidden 5120，top-6，384 experts（DeepSeek-V4.1-Flash）：每 rank 专家数 384/卡数 = 48/24/12/6（8/16/32/64 卡） | 同官方 tests 默认 |
| 启动方式 | 容器内 `python3 test_*.py --num-processes 4`（单机）/ `torchrun --nproc-per-node=1 --nnodes=2 ...`（双机） | `acb run -c configs/supernode/benchmarks-deepep-ep{8,16,32}*.yaml`，head 用 mpirun（slots=1）拉每节点 1 个 driver，driver 再 fork 4 个 worker（1 worker=1 卡） | 容器内 python/torchrun 直接跑 |
| DeepEP 包 | `deep_ep_rpc 1.1.0+dtk2604.torch2110` | `deep_ep`（同名导入） | `deep_ep-1.0.0+supernode.lowlatency.das.opt1.dtk2604-py3-none-any.whl`（`/public/das/lijian.tar.gz`）；超节点上编译产物名为 `deep_ep_rpc`，安装前先确认环境里没有同名 `deep_ep` 防冲突 |
| 镜像 | `1.2.3.4:5000/jenkins/model_test_env/sglang:0.5.18-...-20261010-1521-dpskv4`（ID 8f56ab3fc649） | 复用 glm53-1130-* pod / 容器（hostNetwork，GPU 与 shca 透传） | `1.2.3.4:5000/jenkins/model_test_env/sglang:0.5.12-ubuntu22.04-dtk26.04-py3.10-20260615-2206` |

---

## 二、环境基线（必记）

1. **每节点必须 4 卡**：localRanks=4；1 卡/节点会被海光 XDP Switch 拓扑判定成同机 P2P（via P2P/IPC/Hb）而卡死。（来自 `dcu_deepep.py`/`dcu_plugin_patch.py` 的 `get_deepep_env` 注释与实测）
2. **`DEEP_EP_NORMAL_MNVL=1` 是跨节点 normal 的硬要求**：该 build 在 normal 模式下把 `num_rdma_bytes` 归零，跨节点数据面走 peer-memory fabric；不设直接 `invalid device pointer`。
3. **LL（low_latency）必须反着来**：`unset DEEP_EP_NORMAL_MNVL`，并设置
   `ROCSHMEM_GDR_DISABLE_XDP=1`（超节点不用 XDP 显存，关掉才不报 `hipIpcOpenMemHandle invalid device pointer`）、
   `ROCSHMEM_IPC_MNVL=1`、`ROCSHMEM_HEAP_SIZE=4737418240`、`HIP_BUFFER_EXTRA_SIZE=0`、`ROCSHMEM_MAX_NUM_CONTEXTS=48`。
4. **normal 堆大小**：`ROCSHMEM_HEAP_SIZE=3737418240`（比 LL 小 1GB）。
5. **不要调大 `num_sms`**：本 build 默认 24，超过会踩 kernel 的 SM 假设导致 `VMFault`。
6. **`num_experts % world_size == 0`**：256/8=32、384/8=48、384/16=24、384/32=12、384/64=6。
7. **DTK 软链必须一致**：容器内 `/opt/dtk` 必须软链到实际使用的 dtk（如 `/opt/dtk-26.04.1`），且不同节点版本一致；否则初始化 RCCL 报错。DAS 手册给的容器创建方式：
   ```bash
   docker run -d --name limeng_dpep2 --shm-size 500g --network=host --ipc=host --privileged \
     --device=/dev/kfd --device=/dev/mkfd --device=/dev/dri --group-add video \
     --cap-add=SYS_PTRACE --security-opt seccomp=unconfined \
     -v /public:/workspace -v /opt/dtk-26.04.1/:/opt/dtk-26.04.1/ -v /opt/hyhal:/opt/hyhal:ro \
     <IMAGE_ID> bash
   # 容器内: cd /opt && ln -s dtk-26.04.1 dtk ; ls -l /opt/dtk
   # 安装: cd /workspace/das && pip install deep_ep-1.0.0+supernode.lowlatency.das.opt1.dtk2604-py3-none-any.whl
   ```
8. **`HIP_BUFFER_EXTRA_SIZE=0`**：DAS 建议必设，让节点更稳定。

---

## 三、仪电已知问题：开启 shca IB verbs 后跨节点集合通信失败（RCCL 2.22.3）

（完整版：`D:\sugon\超节点-仪电\仪电-测试报告及测试输出\deepep-1204\RCCL-shca-问题单.md`）

- **现象**：关闭 IB 时跨节点正常；一旦 `NCCL_IB_DISABLE=0 NCCL_IB_HCA=shca NCCL_SOCKET_IFNAME=eno1`，NCCL 识别到 5 张 shca（`PORT_ACTIVE (4)`，400 Gb/sec 4X NDR，`ib_write_bw` 实测 387.55 Gb/s 正常），但跨节点 ring 被建成 IPC：`Channel 02/0 : 7[c5000] -> 2[68000] via P2P/IPC/Hb`，随后报
  `ncclInternalError: Internal check failed. Last error: Message truncated : received 4096 bytes instead of 2048`（固定 2 倍长度，随规模变化仍为 2×）。
- **根因判断**：两个节点 GPU 的 PCI BDF 完全相同（HCU0~3 = 0000:05:00.0 / 0000:36:00.0 / 0000:68:00.0 / 0000:c5:00.0），RCCL 用 busid 作全局唯一标识，无法区分跨节点 GPU，把跨机通信误判为本机 IPC。这也解释了“1 卡/节点被判同机 P2P”“每节点必须凑满 4 卡”的现象。
- **规避（当前基线）**：`NCCL_IB_DISABLE=1`；GLOO 走 `eno1`（172.20.2.x），NCCL 走 `ibp225s0`（11.16.100.x）；`NCCL_SOCKET_IFNAME=ibp225s0`。**不要**设 `NCCL_IB_HCA=shca*`（RCCL 会选到打不开的 verbs，跨机直接崩）。
- **已排除**：换 `NCCL_IB_HCA` 写法（shca_0:1 / 4 卡 / 全 shca）、`NCCL_TOPO_FILE`、`NCCL_P2P_DISABLE=1` 均无效。
- 已向平台提单（唯一 PCI domain / 改 GUID 判定 / 拓扑文件 / 与 p1c1 跨机异常同源性）。

---

## 四、仪电 acb（AIClusterBench）方式（可选路径）

参考 `acb-dcu-runner.py`（自研 DCU runner，等价官方 `tests/elastic/test_ep.py` 的 CLI 与 stdout 版式；acb 直接以 `python3` 调用，参数 `--key value`）：

- 关键参数：`--num-tokens 4096`（normal）/ `128`（low_latency，runner 按 `T<=128` 自动切换）、`--hidden 5120 --num-experts 384 --num-topk 6 --num-processes 4 --num-warmups 50 --num-iters 50 --skip-check --test-first-only`。
- 进程模型：`WORLD_SIZE`=节点数、`RANK`=节点序号；每节点 1 个 driver fork `nproc` 个 worker；`allow_mnnvl=(num_nodes>1)`；`num_qps_per_rank`：normal 用 `num_sms`（默认 24），LL 用 `E // world`；LL 需要 `NVSHMEM_QP_DEPTH`（在 import deep_ep 前设置）。
- 配置要点（yaml）：
  - `ep_mode: internode`（**不能写 `mode: internode`**——acb 的 `mode` 是执行模式 common/native/auto/both，写 internode 会 `ValueError`；DCU 侧用独立键 `ep_mode`）；
  - `node_num` / `nproc_per_node: 4`；`num_tokens: [4096, 128]`（或分开 yaml）；
  - LL 专用 yaml 不要设 `DEEP_EP_NORMAL_MNVL`，并带 `ROCSHMEM_GDR_DISABLE_XDP=1 / ROCSHMEM_IPC_MNVL=1 / ROCSHMEM_HEAP_SIZE=4737418240 / ROCSHMEM_MAX_NUM_CONTEXTS=48 / HIP_BUFFER_EXTRA_SIZE=0`；
  - normal yaml 带 `DEEP_EP_NORMAL_MNVL=1`、`GLOO_SOCKET_IFNAME=eno1`、`NCCL_SOCKET_IFNAME=ibp225s0`、`NCCL_IB_DISABLE=1`。
- 启动（head 节点）：`source /public/share/daihw01/acbench_1124/env.sh`；`export ACB_NODE_LIST=... MASTER_ADDR=... OMPI_ALLOW_RUN_AS_ROOT=1 OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1 OMPI_MCA_oob_tcp_if_include=eno1`；`setsid nohup acb run -c configs/supernode/benchmarks-deepep-ep8.yaml > logs/xxx.log 2>&1 &`。
- 节点池注意：p1c1（1.2.3.4）跨机 NCCL 异常被排除；p1c0（1.2.3.4）不可达；可用 p1c2~p1c9 共 8 节点 32 卡（EP32 可跑，EP64 缺卡）。EP8 用 2 节点（1.2.3.4/113 的 yaml 注释已过时，实际按 `ACB_NODE_LIST` 传的节点为准）。
- 产物：`outputs/supernode-deepep-ep*/`，日志 `logs/*.log`。

---

## 五、DAS supernode / 官方手册要点（deepep性能测试_2）

- **测试节奏**：本测试“每次默认 1 小时、压测 6 次”，node0/node1 各自 `for i in $(seq 1 6)` 循环跑 `test_low_latency.py --pressure-test`，每轮独立日志 `deepep_low_latency_iter${i}_${TIME}.log`，失败即退出；节点 0 与节点 1 脚本仅 `--node-rank` 与 `NCCL_SOCKET_IFNAME` 不同。
- **压测循环**：`test_low_latency.py --pressure-test` 进入 `for seed in range(int(1e9))` 长循环，每个 seed 后重复校验 20 次；可通过 `PRESSURE_SEEDS`（tests_run 副本）或改循环次数控制时长；报告口径 20 seed ≈ 42 分钟。
- **`--num-processes`**：脚本默认 8（吃 8 张卡），按单机实际卡数传（4/8/16/32/40），或改脚本内默认值。
- **多节点并发**：`torchrun --nproc-per-node=1 --nnodes=N --node-rank=<0..N-1> --master-addr=<节点0 IP> --master-port=12345/4456 ./test_*.py --num-processes <卡数>`；所有节点必须同时起，master 必须是节点 0 的 IP，且节点 0 先起。
- **单节点**：`DEEP_EP_NORMAL_MNVL=1 python test_intranode.py --num-processes 16`；`unset DEEP_EP_NORMAL_MNVL; ROCSHMEM_HEAP_SIZE=4737418240 ROCSHMEM_IPC_MNVL=1 python test_low_latency.py --num-processes 16 [--pressure-test]`。
- **从源码编译（无外网的超节点）**：
  1. rocshmem 取 `supernode` 分支，DeepEP 取 `super_node` 分支；
  2. `cp -r rocshmem/* DeepEP-super_node/third-party/rocshmem`；
  3. 注释 `DeepEP-super_node/build.sh` 第 78 行 `git checkout 495c6bd48d931301cbc13fc7ec7c2d09adcd1965`；
  4. `source dtk-26.04.1/env.sh` 后 `bash build.sh rocshmem`；产物在 `dist/`，`pip install` 之；
  5. 验证：`python -c "from deep_ep import version; print(version.__version__)"`。
- **常见报错**：
  - RCCL 初始化报错 → 先查节点间 DTK 是否一致、容器内 `/opt/dtk` 软链是否指对；
  - 某张卡坏/某节点掉卡 → 同样表现为 RCCL 初始化报错；
  - 压测中途 `input/output error`（2026-06-27 案例）→ 查硬盘而非 DeepEP；
  - 偶现压测卡住（2026-06-28 案例）→ 重启容器恢复；
  - 长期结果（2026-06-29）：6 小时压测无断开、无报错、无异常。

---

## 六、压测日志与稳定性口径

- 每 seed：1 次基准 + 20 次结果校验，4 ranks → 21×4 = 84 条 `Dispatch + combine bandwidth`；20 seed = 1680 条。
- `scripts/analyze.py`（原始版）：默认丢弃前 2 条冷启动；输出均值/最低/最高、`avg_t`、`min_t` 均值、`max_t` 峰值、每 seed 进度与错误命中。
- 每 seed 均值波动 = (max_seed_mean − min_seed_mean)/mean ≈ 3.63%（报告写作 <3.7%）；长时衰减用前 1/4 迭代均值 vs 后 1/4 均值（报告 0.5%/42min）。
- 偶发长尾：单次最低 56.72 GB/s、max_t 峰值 718.1 us（seed 11）属正常长尾，不单独判失败。
- dmesg 异常扫描（GPU/HCU 相关）应为 0 条。
