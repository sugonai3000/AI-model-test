# DeepEP 性能测试报告

| 项目   | 内容                            |
| ---- | ----------------------------- |
| 文档版本 | v1.0                          |
| 测试日期 | 2026-10-22                    |
| 测试对象 | p4c8、p4c9 两节点，共 8 卡           |
| 测试内容 | DeepEP 单节点自检、两节点功能验证、两节点低延迟压测 |
| 测试结论 | 通过（详见第五章）                     |

## 一、测试概述

### 1.1 测试背景

本次测试针对 p4c8、p4c9 两台计算节点开展 DeepEP 通信性能测试，覆盖节点内（NVLink/MTCP）与跨节点 dispatch/combine 两条通信路径，包含高吞吐 Normal Kernel（训练 / 推理 Prefill）与低延迟 Low-Latency Kernel（推理 Decoding）两种典型 MoE 通信模式，并对低延迟路径做长时间压力与稳定性验证。

### 1.2 测试目标

| 序号  | 测试目标    | 验证内容                                                  | 结论                             |
| --- | ------- | ----------------------------------------------------- | ------------------------------ |
| 1   | 通信功能正确性 | 长时间运行无数据不一致、hash 校验失败或断言失败                            | 通过，1680 次校验全部一致                |
| 2   | 性能指标    | dispatch/combine 的带宽与时延达到可用水平                         | 通过，8 卡低延迟 70.9 GB/s / 310.7 us |
| 3   | 性能稳定性   | 长时间压测下带宽、时延无明显衰减或异常抖动                                 | 通过，42 分钟衰减 0.5%                |
| 4   | 软件可靠性   | 进程、PyTorch distributed、DeepEP runtime 无异常退出、core dump | 通过                             |
| 5   | 硬件稳定性   | GPU、网卡、链路在持续压力下无掉卡、Xid、降频等异常                          | 通过，dmesg 无 GPU 报错              |

### 1.3 测试范围

- 测试对象：4 卡/节点，共 8 卡
- 测试负载：DeepEP 功能测试（高吞吐、低延迟）与低延迟压测（20 轮，合计 1680 次 dispatch+combine）
- 测试时长：功能测试约 6 分钟，压测 42 分钟

## 二、测试环境

### 2.1 硬件与系统

| 项目     | p4c8                                | p4c9        |
| ------ | ----------------------------------- | ----------- |
| 硬件平台   | Scale-X40                           | Scale-X40   |
| 操作系统   | ScaleOS 26（kernel 6.6.145-10.sl26）  | 同左          |
| GPU    | 4 × HCU（Device ID 0x6430）           | 同左          |
| 宿主 DTK | 26.10（`/opt/dtk -> /opt/dtk-26.10`） | 同左          |
| 通信网卡   | eno2（1.2.3.4/22）                 | 同左          |
| 共享存储   | /public（NFS）                        | 同左          |

### 2.2 软件栈

| 组件      | 版本 / 说明                                                                                                                                |
| ------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| 测试镜像    | `1.2.3.4:5000/jenkins/model_test_env/sglang:0.5.18-ubuntu22.04-dtk26041-py3.10-scalex40-20261010-1521-dpskv4`（ID `8f56ab3fc649`） |
| 容器内 DTK | 26.04                                                                                                                                  |
| Python  | 3.10.12                                                                                                                                |
| PyTorch | 2.11.0                                                                                                                                 |
| DeepEP  | deep_ep_rpc 1.1.0+dtk2604.torch2110                                                                                                    |


### 2.3 容器部署

在两台节点的宿主机上以 root 执行。

**第 1 步：删除旧容器（如存在）**

```Shell
docker rm -f deepep_c8
```

**第 2 步：启动容器**

p4c8 上执行：

```Shell
docker run -d --name deepep_c8 \
  --shm-size 500g \
  --network=host \
  --ipc=host \
  --privileged \
  --device=/dev/kfd \
  --device=/dev/mkfd \
  --device=/dev/dri \
  --device=/dev/infiniband \
  -v /public:/public \
  -v /opt/hyhal:/opt/hyhal:ro \
  --ulimit memlock=-1 \
  8f56ab3fc649 \
  sleep infinity
```

p4c9 上执行（容器名换成 `deepep_c9`）：

```Shell
docker run -d --name deepep_c9 \
  --shm-size 500g \
  --network=host \
  --ipc=host \
  --privileged \
  --device=/dev/kfd \
  --device=/dev/mkfd \
  --device=/dev/dri \
  --device=/dev/infiniband \
  -v /public:/public \
  -v /opt/hyhal:/opt/hyhal:ro \
  --ulimit memlock=-1 \
  8f56ab3fc649 \
  sleep infinity
```

**第 3 步：确认容器可用**

```Shell
docker exec -it deepep_c8 bash
/opt/dtk/bin/rocm-smi --showid
python3 -c "import deep_ep; print('import OK')"
```

> 说明：`/dev/mkfd` 与 `/dev/infiniband` 必须挂载，缺一会导致低延迟路径初始化失败。

### 2.4 工作目录

```
/public/home/USER/deepep_perf_20261022/
├── tests/                   # 测试脚本（test_intranode.py / test_low_latency.py / utils.py 等）
├── tests_run/               # 压测用副本，支持通过环境变量控制压测轮数
├── logs/                    # 测试日志
├── node_run.sh              # 节点侧执行脚本（normal / ll / press 三种模式）
├── launch_2node.sh          # 两节点并发拉起脚本（在登录节点 bastion 上执行）
└── analyze.py               # 压测日志汇总脚本
```

## 三、测试方案

### 3.1 总体思路

测试按"**自检 → 功能 → 压测**"三个阶段递进执行

| 阶段          | 目的                              | 规模     | 预计耗时    |
| ----------- | ------------------------------- | ------ | ------- |
| 阶段一：单节点自检   | 确认容器、DTK、deep_ep 与单机通信正常，排除环境问题 | 单机 4 卡 | 约 2 分钟  |
| 阶段二：两节点功能验证 | 确认跨节点 dispatch/combine 正确性与性能   | 双机8 卡  | 约 4 分钟  |
| 阶段三：两节点压测   | 长时间稳定性与正确性验证                    | 双机8 卡  | 约 42 分钟 |

### 3.2 测试项与参数

| 阶段  | Kernel          | 脚本                    | 数据规模                                                                          | 参数                                  |
| --- | --------------- | --------------------- | ----------------------------------------------------------------------------- | ----------------------------------- |
| 一   | 高吞吐 Normal      | `test_intranode.py`   | 4096 tokens，7168 hidden，top-8 experts，256 experts，FP8 dispatch + BF16 combine | `--num-processes 4`                 |
| 二   | 低延迟 Low-Latency | `test_low_latency.py` | 128 tokens，7168 hidden，top-8 experts，256 experts，FP8 dispatch + BF16 combine  | `--num-processes 4`                 |
| 三   | 低延迟 Low-Latency | `test_low_latency.py` | 同上                                                                            | `--num-processes 4 --pressure-test` |


### 3.3 阶段一：单节点自检（p4c8，4 卡）

**第 1 步：进入容器**

```Shell
docker exec -it deepep_c8 bash
```

**第 2 步：进入测试目录并设置环境变量**

```Shell
cd /public/home/USER/deepep_perf_20261022/tests
export NCCL_IB_DISABLE=1
export NCCL_SOCKET_IFNAME=eno2
export GLOO_SOCKET_IFNAME=eno2
export HIP_BUFFER_EXTRA_SIZE=0
export ROCSHMEM_GDR_DISABLE_XDP=1
```

**第 3 步：运行高吞吐自检**

```Shell
export DEEP_EP_NORMAL_MNVL=1
python3 test_intranode.py --num-processes 4
```

**第 4 步：运行低延迟自检**

```Shell
unset DEEP_EP_NORMAL_MNVL
export ROCSHMEM_HEAP_SIZE=4737418240
export ROCSHMEM_IPC_MNVL=1
python3 test_low_latency.py --num-processes 4
```

### 3.4 阶段二：两节点功能验证（8 卡）

两节点都要执行，区别只在 `--node-rank`：p4c8 为 0，p4c9 为 1；master 地址使用 p4c8 的 1.2.3.4。

**第 1 步：进入容器**

p4c8 上执行：

```Shell
docker exec -it deepep_c8 bash
```

p4c9 上执行：

```Shell
docker exec -it deepep_c9 bash
```

**第 2 步：进入测试目录并设置公共环境变量（两节点都执行）**

```Shell
cd /public/home/USER/deepep_perf_20261022/tests
export NCCL_IB_DISABLE=1
export NCCL_SOCKET_IFNAME=eno2
export GLOO_SOCKET_IFNAME=eno2
export HIP_BUFFER_EXTRA_SIZE=0
export ROCSHMEM_GDR_DISABLE_XDP=1
export ROCSHMEM_MAX_NUM_CONTEXTS=48
```

**第 3 步：运行高吞吐（两节点同时执行）**

两节点都先执行：

```Shell
export DEEP_EP_NORMAL_MNVL=1
export ROCSHMEM_HEAP_SIZE=3737418240
```

p4c8 上执行：

```Shell
torchrun --nproc-per-node=1 --nnodes=2 --node-rank=0 --master-addr=1.2.3.4 --master-port=4456 ./test_intranode.py --num-processes 4
```

p4c9 上执行：

```Shell
torchrun --nproc-per-node=1 --nnodes=2 --node-rank=1 --master-addr=1.2.3.4 --master-port=4456 ./test_intranode.py --num-processes 4
```

**第 4 步：运行低延迟（两节点同时执行）**

两节点都先执行：

```Shell
unset DEEP_EP_NORMAL_MNVL
export ROCSHMEM_HEAP_SIZE=4737418240
export ROCSHMEM_IPC_MNVL=1
```

p4c8 上执行：

```Shell
torchrun --nproc-per-node=1 --nnodes=2 --node-rank=0 --master-addr=1.2.3.4 --master-port=4456 ./test_low_latency.py --num-processes 4
```

p4c9 上执行：

```Shell
torchrun --nproc-per-node=1 --nnodes=2 --node-rank=1 --master-addr=1.2.3.4 --master-port=4456 ./test_low_latency.py --num-processes 4
```

> 说明：`torchrun` 每节点只起 1 个进程，卡内进程由脚本自身拉起，`world_size = nnodes × num-processes = 8`。
> 说明：两节点需几乎同时启动，先起 p4c8 再起 p4c9 即可，`torchrun` 会等待对端。

### 3.5 阶段三：两节点压测（8 卡）

压测在登录节点 bastion 上执行一条命令即可同时拉起两个节点（脚本内部把任务分发到 p4c8 / p4c9）。

**第 1 步：启动压测**

```Shell
sudo bash /public/home/USER/deepep_perf_20261022/launch_2node.sh press 20
```

**第 2 步：查看进度（另开终端）**

```Shell
sudo tail -f /public/home/USER/deepep_perf_20261022/logs/press_s20_rank0_p4c8.log
```

**第 3 步：压测结束后汇总结果**

```Shell
sudo python3 /public/home/USER/deepep_perf_20261022/analyze.py /public/home/USER/deepep_perf_20261022/logs/press_s20_rank0_p4c8.log
```

> 说明：压测轮数由脚本参数控制（`press 20` 表示 20 轮），单轮约 2 分钟。每轮包含 1 次基准调用和 20 次结果校验，共计 1680 次 dispatch+combine 调用。

## 四、测试结果

### 4.1 阶段一：单节点自检结果（p4c8，4 卡）

**高吞吐 Normal Kernel**

| 项目 | 最优配置 | 带宽 | 耗时 |
|---|---|---|---|
| Dispatch (FP8) | SMs 24，NVL chunk 24 | 98.67 GB/s | 1105.72 us |
| Dispatch (BF16) | SMs 24，NVL chunk 24 | 138.50 GB/s | 1527.85 us |
| Combine | SMs 24，NVL chunk 4 | 115.11 GB/s | 1838.18 us |

**低延迟 Low-Latency Kernel**

| 指标 | 带宽 | 时延 |
|---|---|---|
| Dispatch | 90.52 ~ 93.77 GB/s | 80.1 ~ 83.0 us |
| Combine | 94.50 ~ 95.38 GB/s | 152.4 ~ 153.8 us |
| Dispatch + Combine | 75.59 ~ 75.66 GB/s | 291.4 ~ 291.7 us（min_t 274.2，max_t 320.3） |

> 注：上表区间已按 `single_ll_p4c8.log` 全部 4 张卡（rank0–3）实测值校正（原稿 Combine 上限 95.05、时延 152.9~153.0 未覆盖 rank0/rank1 实值）。

自检结论：两个 kernel 均正常完成，结果自校验通过，环境可用。

### 4.2 阶段二：两节点功能与性能结果（8 卡）

**高吞吐 Normal Kernel**

| 项目 | 最优配置 | 带宽 | 耗时 |
|---|---|---|---|
| Dispatch (FP8) | SMs 24，NVL chunk 30 | 106.97 / 107.56 GB/s | 1487.95 / 1487.89 us |
| Dispatch (BF16) | SMs 24，NVL chunk 20 | 130.51 / 131.25 GB/s | 2365.17 / 2364.74 us |
| Combine | SMs 24，NVL chunk 2 | 114.10 / 114.73 GB/s | 2705.34 / 2705.16 us |

> 注：Normal 表「/」两侧依次为 **p4c9 / p4c8**（p4c8 三项均略高）。

**低延迟 Low-Latency Kernel**

| 指标 | 带宽 | 时延 |
|---|---|---|
| Dispatch | 83.40 ~ 85.26 GB/s | 88.1 ~ 90.1 us |
| Combine | 88.04 ~ 90.18 GB/s | 161.2 ~ 165.1 us |
| Dispatch + Combine | 70.94 ~ 70.97 GB/s | 310.7 ~ 310.8 us（min_t 296.0，max_t 333.9） |

跨节点结论：相比单节点，Dispatch+Combine 带宽 75.6 → 70.9 GB/s（−6.2%），时延 291.7 → 310.7 us（+6.5%），衰减在 10% 以内，跨节点链路无瓶颈。

### 4.3 阶段三：压测结果（8 卡，20 轮）

**基本参数**

| 项目 | 内容 |
|---|---|
| 测试时间 | 2026-10-22 17:31:22 ~ 18:13:20（约 42 分钟） |
| 轮数 | 20 轮，共 1680 次 dispatch+combine |
| 规模 | 2 节点 × 4 卡 = 8 卡 |

**总体结果（p4c8）**

| 指标 | 均值 | 最好 | 最差 |
|---|---|---|---|
| Dispatch+Combine 带宽 | 70.62 GB/s | 72.39 GB/s | 56.72 GB/s |
| Dispatch+Combine 时延 | 312.3 us | 304.6 us | 388.8 us |
| 单次 min_t | 296.7 us | — | max_t 峰值 718.1 us |
| Dispatch | 84.50 GB/s / 89.2 us | — | 最低 45.34 GB/s |
| Combine | 88.40 GB/s / 164.6 us | — | 最低 66.82 GB/s |

p4c9 与 p4c8 基本一致：Dispatch+Combine 均值 70.62 GB/s、时延 312.3 us、Dispatch 84.23 GB/s、Combine 88.56 GB/s。

**稳定性**

| 检查项 | 结果 |
|---|---|
| 每轮均值带宽 | 69.20 ~ 71.76 GB/s，波动 < 3.7% |
| 前 1/4 迭代 vs 后 1/4 迭代 | 71.05 → 70.68 GB/s（42 分钟衰减 0.5%） |
| 低于 65 GB/s 的迭代 | 16 / 1680（0.95%） |
| 低于 60 GB/s 的迭代 | 8 / 1680（0.48%），最低一次 56.72 GB/s |
| 错误 / 断言 / hash 失败 | 0 |
| GPU 相关 dmesg 报错 | 0 |

### 4.4 结果汇总

| 阶段 | 测试项 | 规模 | 带宽 | 时延 | 结论 |
|---|---|---|---|---|---|
| 一 | 高吞吐 Normal | 4 卡 | FP8 98.67 / BF16 138.50 / Combine 115.11 GB/s | 1105.72 / 1527.85 / 1838.18 us | 通过 |
| 一 | 低延迟 | 4 卡 | 75.6 GB/s（D+C） | 291.7 us | 通过 |
| 二 | 高吞吐 Normal | 8 卡 | FP8 107.0 / BF16 130.5 / Combine 114.1 GB/s | 1487.9 / 2364.7 / 2705.2 us | 通过 |
| 二 | 低延迟 | 8 卡 | 70.9 GB/s（D+C） | 310.7 us | 通过 |
| 三 | 低延迟压测 | 8 卡 | 70.62 GB/s（均值） | 312.3 us | 通过 |

## 五、结论

1. **功能正确性**：压测 1680 次 dispatch+combine 校验结果全部一致，无断言失败、无 hash 校验失败、无进程异常退出。
2. **性能水平**：8 卡（2 节点 × 4 卡）低延迟 Dispatch+Combine 达到 70.9 GB/s / 310.7 us；高吞吐 FP8 dispatch 107.0 GB/s、BF16 dispatch 130.5 GB/s、combine 114.1 GB/s。
3. **跨节点开销**：单节点到两节点，带宽衰减 6.2%、时延增加 6.5%，在可接受范围内，`eno2` 跨节点链路正常。
4. **长时间稳定性**：42 分钟、1680 次迭代，带宽衰减 0.5%，波动小于 3.7%，无 GPU 相关报错，满足长时间运行要求。
5. **总体结论**：p4c8 / p4c9 两节点在本次测试规模下 DeepEP 通信功能正常、性能稳定，具备支撑 MoE 训练 / 推理通信的能力。
6. **后续建议**：
   - 当前仅覆盖 8 卡规模，如需评估扩展性，可在 16 卡/节点规模上复测。
   - 可延长压测时长（如 6 轮 × 1 小时）进一步验证长期稳定性。

## 附录

### A. 日志清单

路径：`/public/home/USER/deepep_perf_20261022/logs/`

| 文件 | 对应阶段 | 内容 |
|---|---|---|
| `single_intranode_c8.log` | 阶段一 | 单节点 4 卡高吞吐 |
| `single_ll_p4c8.log` | 阶段一 | 单节点 4 卡低延迟 |
| `normal_rank0_p4c8.log` / `normal_rank1_p4c9.log` | 阶段二 | 两节点 8 卡高吞吐 |
| `ll_rank0_p4c8.log` / `ll_rank1_p4c9.log` | 阶段二 | 两节点 8 卡低延迟 |
| `press_s20_rank0_p4c8.log` / `press_s20_rank1_p4c9.log` | 阶段三 | 两节点 8 卡压测（20 轮） |

### B. 常用命令

**两节点功能验证（在 bastion 上执行）**

```Shell
sudo bash /public/home/USER/deepep_perf_20261022/launch_2node.sh normal
```

```Shell
sudo bash /public/home/USER/deepep_perf_20261022/launch_2node.sh ll
```

**两节点压测（在 bastion 上执行）**

```Shell
sudo bash /public/home/USER/deepep_perf_20261022/launch_2node.sh press 20
```

**压测结果汇总（在 bastion 上执行）**

```Shell
sudo python3 /public/home/USER/deepep_perf_20261022/analyze.py /public/home/USER/deepep_perf_20261022/logs/press_s20_rank0_p4c8.log
```
