---
name: dcu-deepep-perf-test
description: 在海光 DCU 超节点（曙光 Scale-X40 / ScaleOS，DTK 26.04，RCCL 2.22.3）上执行 DeepEP 通信性能测试并排障。当用户要求跑 DeepEP 测试、验证 dispatch/combine 带宽与时延、做低延迟压测与稳定性统计、或复现《DeepEP 性能测试报告_v1.0》（单节点自检 → 两节点功能验证 → 两节点 20 seed 压测）时使用。也适用于按 AIClusterBench（acb）方式或 DAS supernode wheel 方式部署 DeepEP 测试环境。
agent_created: true
---

# DeepEP 通信性能测试（DCU 超节点）

## 主依据与口径

以 `references/report-v1.0.md`（2026-10-22，p4c8/p4c9 两节点 × 4 卡）为主流程：

| 项 | 报告实测基线 |
|---|---|
| 平台 | Scale-X40，ScaleOS 26（6.6.145-10.sl26），4 × HCU（Device ID 0x6430）/节点 |
| 软件 | 容器内 DTK 26.04，Python 3.10.12，PyTorch 2.11.0，RCCL 2.22.3，`deep_ep_rpc 1.1.0+dtk2604.torch2110` |
| 镜像 | `1.2.3.4:5000/jenkins/model_test_env/sglang:0.5.18-ubuntu22.04-dtk26041-py3.10-scalex40-20261010-1521-dpskv4`（本地 ID `8f56ab3fc649`） |
| 测试参数 | 4096 tokens（normal）/ 128 tokens（LL），hidden 7168，top-8，256 experts，FP8 dispatch + BF16 combine |
| 三阶段 | ① 单节点 4 卡自检（~2 min）→ ② 两节点 8 卡功能（~4 min）→ ③ 两节点 8 卡压测 20 seed（~42 min） |

> 另一套参数口径（DeepSeek-V4.1-Flash，hidden 5120 / 384 experts / top-6）用于仪电 acb 配置，见 `references/tuning-and-pitfalls.md`，不要与报告 v1.0 混用。

## 前置条件（缺项先向使用者确认，不要猜）

1. **NODE0 / NODE1**：两台待测节点主机名或 SSH 目标（node-rank 0 / 1），以及可同时 SSH 到两台的 head 节点。
2. **MASTER_ADDR**：节点 0 的通信网卡 IP（报告为 `1.2.3.4`）。
3. **IFACE**：通信网卡名（报告为 `eno2`；用 `ip -o -4 addr show | grep <MASTER_IP>` 确认）。每节点 DTK 版本/`/opt/dtk` 指向必须一致。
4. **WORK_DIR**：两节点共享、容器内同路径可见的工作目录（如 `/public/home/<user>/deepep_perf_YYYYMMDD`）。**必须由使用者指定**；未给出先问。
5. **IMAGE / CONTAINER**：默认镜像取上表名；容器默认 `deepep_<hostname>`。镜像拉不到时向使用者要仓库地址，用 `IMAGE=` 传入。
6. **每节点卡数 NPROC**：默认 4，是本环境硬约束（1 卡/节点会被判成同机 P2P 卡死，见排障）。
7. **压测 seeds 数**：默认 20（约 42 分钟）；框定长时间稳定性时用报告建议的延长方案。

## 工作目录约定

```
$WORK_DIR/
├── tests/          # test_intranode.py / test_low_latency.py / utils.py 等（单测用）
├── tests_run/      # 压测副本，支持 PRESSURE_SEEDS 环境变量控制 seed 数
├── logs/           # 测试日志（脚本自动创建）
├── node_run.sh     # 单节点执行器（从本技能 scripts/ 拷入）
├── analyze.py      # 压测日志汇总（从本技能 scripts/ 拷入）
└── parse_bench.py  # 单测日志汇总（从本技能 scripts/ 拷入）
```

若 `$WORK_DIR/tests` 尚不存在，先向使用者索要 DeepEP tests（来源：`/public/das/lijian.tar.gz` 内含 tests、`tests-super_node.zip`，或从已装好的同版本环境目录复制）；`tests_run` 为 `tests` 的副本并按需改为读取 `PRESSURE_SEEDS`（默认每 seed 1 次基准 + 20 次校验 = 21×4 ranks = 84 迭代；20 seed ≈ 42 min）。

## 执行步骤

### 阶段 0：部署容器 + 环境校验（两节点各执行一次）

```bash
# head 上先把脚本放到共享 WORK_DIR（若共享盘可直接 cp）
cp scripts/* "$WORK_DIR"/   # 或只拷需要的脚本；共享盘直接 cp 即可

# 在两台节点上分别（root）：
WORK_DIR=<WORK_DIR> bash "$WORK_DIR/deploy_container.sh"
WORK_DIR=<WORK_DIR> IFACE=<IFACE> NPROC=4 bash "$WORK_DIR/verify_env.sh"
```

- `deploy_container.sh` 幂等：已有同名容器则复用；否则按报告 §2.3 参数创建（`--shm-size 500g --network=host --ipc=host --privileged`，透传 `/dev/kfd /dev/mkfd /dev/dri /dev/infiniband`，`-v $WORK_DIR:$WORK_DIR`、`-v /opt/hyhal:/opt/hyhal:ro`、`--ulimit memlock=-1`）。缺 `/dev/mkfd` 或 `/dev/infiniband` 时低延迟初始化必失败。
- `verify_env.sh` 检查容器运行、设备节点、`/opt/dtk` 实际指向、`rocm-smi`、`torch` / `deep_ep` 可导入、卡数、`$IFACE` 网卡存在。**对比两节点输出的 `/opt/dtk -> ...` 必须一致**，不一致先修软链再测。

### 阶段 1：单节点自检（节点 0，4 卡，约 2 分钟）

```bash
WORK_DIR=<WORK_DIR> IFACE=<IFACE> NPROC=4 bash "$WORK_DIR/single_node.sh"
```

等价于报告 §3.3：先 `DEEP_EP_NORMAL_MNVL=1 ROCSHMEM_HEAP_SIZE=3737418240 python3 test_intranode.py --num-processes 4`，再 unset `DEEP_EP_NORMAL_MNVL` 并设 `ROCSHMEM_HEAP_SIZE=4737418240 ROCSHMEM_IPC_MNVL=1` 跑 `test_low_latency.py --num-processes 4`；日志落 `logs/single_intranode_<host>.log` / `logs/single_ll_<host>.log`，并自动调用 `parse_bench.py` 汇总。

### 阶段 2：两节点功能验证（8 卡，约 4 分钟）

```bash
NODE0=p4c8 NODE1=p4c9 MASTER_ADDR=<NODE0_IP> WORK_DIR=<WORK_DIR> IFACE=<IFACE> \
  bash "$WORK_DIR/launch_2node.sh" normal
NODE0=... NODE1=... MASTER_ADDR=... WORK_DIR=... IFACE=... \
  bash "$WORK_DIR/launch_2node.sh" ll
```

- 脚本在 head 上并发 SSH 两节点执行 `node_run.sh`，日志 `logs/normal_rank{0,1}_<host>.log`、`logs/ll_rank{0,1}_<host>.log`。
- 汇总：`python3 $WORK_DIR/parse_bench.py $WORK_DIR/logs/normal_rank*.log $WORK_DIR/logs/ll_rank*.log`。报告里的两节点区间是两个节点日志的并集（跨两文件对各 rank 取 min/max），例如 ll 两节点 Dispatch 83.40~85.26 GB/s。
- 手工复跑（排障用）：两节点分别 `docker exec -it <容器> bash`，`cd $WORK_DIR/tests`，导出公共变量（见下表），节点 0 `torchrun --nproc-per-node=1 --nnodes=2 --node-rank=0 --master-addr=$MASTER_ADDR --master-port=4456 ./test_intranode.py --num-processes 4`，节点 1 把 `--node-rank` 改 1 并几乎同时启动（先 0 后 1）。

### 阶段 3：两节点压测（8 卡，默认 20 seed ≈ 42 分钟）

```bash
NODE0=... NODE1=... MASTER_ADDR=... WORK_DIR=... IFACE=... \
  bash "$WORK_DIR/launch_2node.sh" press 20
```

- 跑的是 `tests_run/test_low_latency.py --pressure-test`，`PRESSURE_SEEDS=20`，该 build 需要跨节点 `ROCSHMEM_IPC_MNVL=1` 且 **不能**带 `DEEP_EP_NORMAL_MNVL`。
- 查看进度：`grep -c "Testing with seed" $WORK_DIR/logs/press_s20_rank0_<NODE0>.log`；`tail -f $WORK_DIR/logs/press_s20_rank0_<NODE0>.log`。
- 汇总两节点日志：
  ```bash
  python3 $WORK_DIR/analyze.py $WORK_DIR/logs/press_s20_rank0_<NODE0>.log
  python3 $WORK_DIR/analyze.py $WORK_DIR/logs/press_s20_rank1_<NODE1>.log
  ```
  输出：seed 数、D+C 迭代数、去冷启动均值/最低/最高带宽与时延、单次 min_t/max_t、错误命中数。

### 阶段 4：稳定性与硬件侧校验（压测前后各采一次）

```bash
# 两节点各跑：GPU 相关内核日志（报告要求 0 条新增异常）
dmesg -T | grep -iE "amdgpu|hcu|gpu.*(reset|fault|error)|xid|ring.*timeout" | tail -n 20
# 卡状态（温度/功耗/是否掉卡）
/opt/hyhal/bin/hy-smi 2>/dev/null | head -n 20
# 日志错误兜底扫描
grep -inE "Traceback|AssertionError|RuntimeError|hash mismatch|Error: seed=" $WORK_DIR/logs/*.log
```

## 判读标准

| 检查项 | 通过条件 | 报告 v1.0 8 卡实测参考 |
|---|---|---|
| 功能正确性 | 无 Traceback / 断言失败 / hash 校验失败 / 进程异常退出 | 压测 1680 次校验全部一致，错误 0 |
| 高吞吐 Normal（8 卡） | 相对基线无异常衰减（±10% 内） | FP8 dispatch 107.0 GB/s / 1487.9 us；BF16 130.5 / 2364.7 us；combine 114.1 / 2705.2 us |
| 低延迟 LL（8 卡） | 相对基线无异常衰减 | D+C 70.9 GB/s / 310.7 us（Dispatch 84.5 / 89 us，Combine 88.5 / 163 us） |
| 跨节点开销 | 带宽衰减 <10%，时延增加 <10% | 对比 4 卡：75.6→70.9 GB/s（−6.2%），291.7→310.7 us（+6.5%） |
| 压测稳定性 | 每 seed 均值波动小、前后半程无衰减、坏点占比低、0 错误 | 20 seed 均值 70.62 GB/s / 312.3 us；每 seed 69.20~71.76（<3.7%）；前 1/4→后 1/4 衰减 0.5%；<65 GB/s 迭代 16/1680（0.95%），最低 56.72 |
| 硬件稳定性 | 无新增 GPU 报错、无掉卡/降频 | dmesg 0 条，GPU 正常 |
| 单节点自检基线（4 卡） | 环境一致时的对照 | FP8 98.67 / BF16 138.50 / Combine 115.11 GB/s；LL D+C 75.6 GB/s / 291.7 us |

压测偶发单次尖峰（单次 49~57 GB/s 或 max_t 700+ us）属长尾，不单独判失败；看均值、每 seed 波动与坏点占比。

## 环境变量速查（脚本已内置，手工执行时照此）

| 变量 | normal 高吞吐 | ll 低延迟 | press 压测 |
|---|---|---|---|
| `DEEP_EP_NORMAL_MNVL` | `1` | 必须 unset | 必须 unset |
| `ROCSHMEM_HEAP_SIZE` | `3737418240` | `4737418240` | `4737418240` |
| `ROCSHMEM_IPC_MNVL` | —（脚本 common 带 1） | `1` | `1` |
| `PRESSURE_SEEDS` | — | — | seed 数（默认 20） |
| 脚本 | `tests/test_intranode.py` | `tests/test_low_latency.py` | `tests_run/test_low_latency.py --pressure-test` |

三模式公共变量：`NCCL_IB_DISABLE=1`、`NCCL_SOCKET_IFNAME=$IFACE`、`GLOO_SOCKET_IFNAME=$IFACE`、`HIP_BUFFER_EXTRA_SIZE=0`、`ROCSHMEM_GDR_DISABLE_XDP=1`、`ROCSHMEM_MAX_NUM_CONTEXTS=48`。`torchrun` 用 `--nproc-per-node=1 --nnodes=2 --master-port=4456`，卡内进程由脚本按 `--num-processes 4` 自行拉起（world_size = 2×4 = 8）。

## 排障（详细见 `references/tuning-and-pitfalls.md`）

| 现象 | 处理 |
|---|---|
| 容器起来但低延迟初始化失败 | 确认容器带 `/dev/mkfd`、`/dev/infiniband`；`ROCSHMEM_GDR_DISABLE_XDP=1`、`ROCSHMEM_IPC_MNVL=1`、`HIP_BUFFER_EXTRA_SIZE=0` 是否齐全 |
| 跨节点 normal 报 invalid device pointer | 必须 `DEEP_EP_NORMAL_MNVL=1`（该 build normal 模式把 `num_rdma_bytes` 归零，跨节点靠 peer-memory fabric） |
| 初始化 RCCL 报错 | 两节点 DTK 版本或 `/opt/dtk` 软链不一致；确认指向同一版本后再跑 |
| 跨机集合通信 `Message truncated: received 4096 bytes instead of 2048`（2 倍长度） | 仪电环境已知问题：两节点 GPU PCI BDF 相同导致 RCCL 误判 IPC（仅开 `shca` verbs 时触发）；规避 `NCCL_IB_DISABLE=1` 走 IPoIB，详见 references 的 RCCL 问题单摘要 |
| 初始化即失败/单卡或 1 卡每节点卡死 | 每节点必须 4 卡（`nproc_per_node=4`）；报错先查掉卡（`hy-smi`） |
| `num_experts` 断言 | `num_experts % world_size == 0`（256/8=32、384/8=48、384/32=12） |
| `VMFault` 或 kernel 异常 | 不要设 `num_sms > 24`（该 build 默认 24，超过踩 kernel SM 假设） |
| 压测跑不完/中断 | 单机硬盘 I/O error 或节点偶现卡住（历史案例：重启容器恢复）；看日志尾部与 dmesg |

## 参考文件

- `references/report-v1.0.md`：主报告全文（测试环境、三阶段命令、结果表、结论、附录日志清单）。
- `references/tuning-and-pitfalls.md`：仪电 `deepep-1204`（acb 方案、RCCL shca 问题单、环境基线、EP8/16/32 配置）与 `deepep性能测试_2`（DAS supernode wheel、dtk 软链、6×1h 压测手册、历史故障）提炼。
- `references/original-20261022/`：港大浦东报告实际执行脚本原版（`node_run.sh`、`node_single_ll.sh`、`launch_2node.sh`）。
- `references/acb-dcu-runner.py`：仪电 acb 方式的 DCU DeepEP runner（EP8/16/32 yaml 调用的自研基准，可独立 `python3` 运行）。
