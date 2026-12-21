---
name: acb-infer-perf-test
description: 用 ACB（inference_perf）对 OpenAI 兼容推理服务做端到端性能测试与 SLO 拐点判定，流程为冒烟 → 并发 2^n 主阶梯 → 拐点细化 → 每档独立 seed 隔离复测 → 汇总出报告 → 恒等式自校验，自带脚本与配置模板；agentic 多轮回放走 aiperf 后端，含语料烘焙与环境自检。当需要测 TTFT/TPOT/吞吐、判定可用并发上限、为别的模型或项目复刻同一套压测流程，或需要 ACB / inferencex / aiperf 的 benchmark 配置与脚本时使用。触发词：性能测试、压测、TTFT、TPOT、并发拐点、可用并发、吞吐拐点、inference_perf、acb 压测、agentic 压测、trace 回放、aiperf、推理性能报告。
agent_created: true
---

# 在线推理性能测试（ACB / inference_perf）

一套在真实超节点上跑通、并出过正式报告的压测流程。目标产出是「每个场景的最大达标并发 + 该档吞吐」，
以及一份由原始 JSON 程序化计算出来的报告。

## 适用范围

| 适用 | 不适用 |
| --- | --- |
| 任何对外暴露 OpenAI 兼容 `/v1/chat/completions` 的服务（单机 / PD 分离 / MoE） | 非 OpenAI 协议、需要自定义 client 的服务 |
| 定长 ISL/OSL 的定长压测（走 inferencex 后端）、多轮 trace 回放的 agentic 压测（走 aiperf 后端） | 纯离线 batch 推理吞吐 |
| 需要「SLO 约束下能扛多少并发」这个结论 | 只看单请求极限延迟的微基准 |

相关但不同的技能：`llm-api-perf-bench` 是 vLLM 侧的档位爬坡脚本；`glm53-pd-launch` 负责把 PD 服务拉起来。
本技能只管「服务已就绪之后」怎么压、怎么判。

两条支路不要混：定长走 inferencex（`cases.yaml` 的 standard/prefill/decode）；
agentic 走 aiperf，前置物和失败模式完全不同，见 `references/agentic.md`。

## 硬约束（不满足则数据不可用）

1. **压测客户端与服务必须同机柜内网** —— 跨交换机时测到的是网络，不是机器能力。
2. **每档请求数 = 并发 × 10** —— 少于这个数统计不稳，多了只是白烧时间。
3. **成功率必须 100%** —— 99% 也要判该档无效并重跑，不能记为「接近通过」。
4. **SLO 用 p90，不用均值** —— 定长 1K/8K：p90 TTFT ≤ 5 s；64K/128K：≤ 15 s；所有场景 p90 TPOT ≤ 30 ms。
5. **每档独立 output_dir** —— `summarize.py` 每个用例只读最新一份 `results_*.json`，混在一起会张冠李戴。
6. **前缀缓存必须在语料侧切断** —— 靠每档唯一 `seed`，不靠改引擎参数（改参数会同时改变 decode 行为，前后不可比）。

## 执行流程

### 第 0 步：先问清 5 个输入

向用户确认，不要猜：

1. 服务入口（VIP/域名 + 端口，PD 分离时是 router，不是某个引擎 pod 的 IP）
2. served model name（`curl <入口>/v1/models` 返回的 `id`）
3. 测试范围：哪些 ISL/OSL、SLO 阈值、并发阶梯到多大
4. 压测客户端放在哪台机器/容器（必须与服务同机柜内网）
5. tokenizer 从哪来（容器内模型目录，或已有的共享盘副本）

### 第 1 步：铺工作区

```bash
mkdir -p <WORK_ROOT> && cd <WORK_ROOT>
cp -r <skill 目录>/scripts/* .
```

`<skill 目录>` 为本技能所在目录（与 `scripts/`、`references/` 同级）。

### 第 2 步：准备环境（三件事：ACB 本体 → inferenceX 仓库 → pip 依赖）

**顺序别乱**：ACB 本体先能跑 `acb --version`，再落 inferenceX，最后 pip 依赖兜底。

```bash
# ① ACB 本体（aiclusterbench 源码；目标机已装则跳过）
export PYTHONPATH=<aiclusterbench 源码目录>   # 集群参考：/public/home/USER/xyzbench-master
acb --version                                 # 期望 0.6.0

# ② inferenceX 仓库（benchmark_serving.py 真身所在地）
#    途径 0（首选）：skill 自带离线副本，直接解包即用（scripts/inferencex/ 下已含 infx/ 全套）
#    铺工作区时一并拷走：<WORK_ROOT>/inferencex/infx/bench_serving/_acb_bench_serving.py 即 inferencex_path
#    途径 1：目标机已装，探测后直接用
python3 -c "import infx, os; print(os.path.dirname(infx.__file__))"
#    途径 2：都没有，从任一已跑通的机器**整目录**拷贝（保持 infx/bench_serving/ 两级结构）：
#    scp -r <旧机>:/public/home/USER/1030/inferencex/inferencex-e2e/infx  <目标目录>/infx
#    集群参考路径：/public/home/USER/1030/inferencex/inferencex-e2e/infx（2026-10-30 副本，实测可用）

# ③ pip 依赖
bash env_setup.sh --check     # 只探测缺包
bash env_setup.sh             # 缺什么装什么（离线优先，失败转代理）
acb list | head               # 能列出 inference_perf 才算通
```

**inferenceX 三条铁律**（`_acb_bench_serving.py` 壳的加载契约决定的）：

1. **壳不带真身**：skill 只带 2KB 的适配壳，它靠 `runpy` 按 `infx.bench_serving.benchmark_serving`
   包模块加载真身——真身不在，壳必报 ImportError。真身随 inferenceX 仓库走，永远是整仓库级别获取。
2. **整目录拷贝，不要单拷文件**：真身依赖同目录的 `backend_request_func.py` /
   `benchmark_outcome.py` / `benchmark_utils.py` / `encoding_dsv4.py`（包内相对导入），
   单拷 `benchmark_serving.py` 必挂。
3. **壳必须与真身同目录**：壳按 `Path(__file__).parents[2]` 反推包根进 `sys.path`，
   换目录摆放会推错仓库根。拷完后 `inferencex_path` 指向
   `<目标目录>/infx/bench_serving/_acb_bench_serving.py`。

链路快速自检（不用等冒烟）：

```bash
python3 -c "import infx.bench_serving, os; print(os.path.dirname(infx.bench_serving.__file__))"
# 能打印 bench_serving 目录即包结构 OK；最终是否真通由第 4 步冒烟把关
```

### 第 2b 步：agentic 环境（只跑 agentic 才需要）

agentic 不走 inferencex，走 **aiperf**，而且多一样东西要备：语料。三件前置物缺一不可——
aiperf venv（须含 `datasets`）、HF_HOME 语料（原始快照 **+** baked 预处理缓存）、tokenizer 目录。

**语料不用自己造**：本技能自带 `assets/agentic-kit/`（跑通过的配置 + 六档原始结果 + bake/probe 脚本），
95 MB 语料包默认在 `D:/sugon/_assets/acb-agentic/`。到目标机上一条命令铺开：

```bash
bash agentic_assets.sh --info                          # 资产在哪
bash agentic_assets.sh --untar /data/hf --bake \
  --python /data/aiperf-venv/bin/python                # 解包成 /data/hf/agentic-hf-cache 并重 bake
```

⚠️ 语料包是软链结构，**不能在 Windows 上解**（`Cannot create symlink ... Operation not permitted`），
只在 Linux 目标机上解。跨机换 `datasets` 版本后必须重 bake，别直接拷缓存。

**aiperf venv 也不用现装**：离线 wheel 包（139 个 / 225MB，`aiperf==0.13.0` + `datasets==4.8.4`
全量依赖，Linux x86_64 / Py3.12 交叉下载）在 `D:/sugon/_assets/acb-agentic/wheels-py312-linux/`。
传到目标机后全程 `--no-index`，零外网请求：

```bash
python3 -m venv /data/aiperf-venv
/data/aiperf-venv/bin/pip install --no-index --find-links <wheels目录> aiperf==0.13.0 datasets==4.8.4
```

⚠️ wheel 里 cp312 二进制轮子对 Python 版本硬匹配——**传包前先确认目标机是 3.12.x**，
并用 `--wheels` 预检：

一次性自检：

```bash
bash agentic_setup.sh --check \
  --aiperf /data/aiperf-venv/bin/aiperf \
  --hf-home /data/hf/agentic-hf-cache \
  --tokenizer /data/tokenizer \
  --wheels <wheels目录>          # 传包前先单独跑：sha256 + 版本匹配 + dry-run 解析
# 缺缓存时加 --bake 重建（bake 必须用将来跑 aiperf 的那个解释器）
```

脚本只诊断不联网、不发请求；退出码 3 表示有阻塞项。
语料获取、bake 契约、字段含义、判读与踩坑全在 `references/agentic.md`；
实测六档基线、SLO 破线位置和两个读表陷阱在 `references/agentic-reference-run.md`。

**离线副本版本与已知限制**：`scripts/inferencex/` 副本取自集群
`/public/home/USER/1030/inferencex/inferencex-e2e/infx`（2026-10-30 版，2026-11-03 经 E-Shell 通道
base64 分块拉取，md5 校验一致）。研发在 `KNOWN_LIMITATION.md` 中声明：小模型 + 超高 QPS +
短 ISL/OSL 场景下该客户端会 **client-bound**（客户端成瓶颈），InferenceX 官方不覆盖该场景；
本技能面向的大模型 / 长 ISL/OSL / agentic 场景不受影响，但若拿去压小模型短请求要心里有数。
若研发更新了 inferenceX，以集群最新版为准重新同步副本。

### 第 3 步：改配置（四处，详见 references/fields.md）

| 改哪里 | 改什么 |
| --- | --- |
| `cases.yaml` 的 `target` 段 | 服务入口、模型名、tokenizer 目录、压测后端入口、引擎 metrics 地址 |
| `cases.yaml` 的 `run.concurrency` 与各用例 `concurrency` | 并发阶梯；长上下文单独收窄 |
| `cases.yaml` 里 agentic 用例的 `agentic` 段 | `hf_home`、`aiperf_cli`、`duration_seconds`、`trace_dataset`（见 `agentic.md` 第四节） |
| `smoke.yaml` / `knee.yaml` 的 `target` 段 | 与 `cases.yaml` 保持一致 |

`gen_retest.py` / `read_results.py` / `audit_perf.py` 用 `WORK_ROOT` 环境变量定位工作目录，
`run_retest.sh` 用 `WORK_ROOT` 与 `ACB` 定位，脚本内不再有写死路径。

### 第 4 步：冒烟（必做）

```bash
python3 gen_config.py --cases smoke.yaml --out configs_smoke
acb exec -b inference_perf -c configs_smoke/SMOKE-01.yaml -o ./outputs/smoke --run-id SMOKE-01
```

验收三项，缺一不可：

1. HTTP 200 且 `completed == num_prompts`；
2. `./outputs/smoke/.../results_*.json` 真的落盘（不是只有打屏）；
3. 日志里 metrics 采集不是 `unavailable`。

agentic 的冒烟单独一套（`agentic_smoke.yaml`，300 s / c=1），判据也不同：

```bash
bash run_perf.sh --cases agentic_smoke.yaml --tag ag_smoke
```

1. `.clean.log` 里能看到完整的 `aiperf profile` 命令；
2. `completed > 0`（时长驱动，不是 `== num_prompts`；参考值 15）；
3. `profile_export_aiperf.json` 落盘。

**冒烟档的 `submission_valid` 必然是 `false`，原因串是 `["unsafe_override"]`**——300 s 低于 900 s
硬下限，ACB 自动补了 `--unsafe-override`。这是预期表现，不是故障；`submission_valid` 只在正式档当门用。

### 第 5 步：主阶梯

```bash
bash run_perf.sh --dry-run                  # 先看要跑什么，不发请求
bash run_perf.sh --tag official1 --check    # --check 先探活，不通立即中止
```

按 2ⁿ 从 1 递增，长上下文用例在用例里覆盖 `concurrency` 收窄。
产物：`logs/<case>_<tag>.log`（打屏原样）、`.clean.log`（`\r` 换行）、`logs/run_index_<tag>.tsv`、`outputs/perf/`。

### 第 6 步：拐点细化

在主阶梯给出的区间内取点，把「区间」收敛成「点」：

```
区间 = [最后一个达标 2ⁿ 档, 第一个不达标 2ⁿ 档]
步长 = 区间宽度 ÷ 4，取 3 个内插点
```

把内插点写进 `knee.yaml` 的 `concurrency`，然后 `bash run_perf.sh --cases knee.yaml --tag knee1`。

### 第 7 步：隔离复测（关键，别省）

主阶梯里后跑的档会命中前一档留下的前缀缓存，TTFT 系统性偏低。修法是每档唯一 seed：

```bash
python3 gen_retest.py --plan "TC-6.2-03=5,6,7,8; TC-6.2-02=24,28,32"
WORK_ROOT=$PWD bash run_retest.sh
WORK_ROOT=$PWD python3 read_results.py
```

`--plan` 只写「用例 id = 要复测的并发档」，ISL/OSL 与服务参数自动从 `cases.yaml` 读。
复测结论覆盖首轮同档数值；未复测的档保留首轮值，并在报告里标注。

### 第 8 步：汇总与自校验

```bash
python3 summarize.py --cases cases.yaml --root ./outputs/perf --tag final
python3 summarize.py --cases cases.yaml --root ./outputs/perf \
    --extra-root ./outputs/knee --tag final          # 把拐点数据并进主报告
WORK_ROOT=$PWD python3 audit_perf.py                 # 恒等式对账
```

`audit_perf.py` 校验 7 项恒等式（完成数、token 数、吞吐一致性、中位 ≤ p90 ≤ p99、吞吐随并发单调等），
`audit_issues.txt` 为 `NO_ISSUES` 才能定稿。

## 结论怎么写

每个场景给三样东西：

1. **最大达标并发**（取达标侧，保守值）；
2. **首个不达标档**及破线指标（TTFT 还是 TPOT）；
3. **该档吞吐**（input / output / total tok/s）。

再补一句形态判断，让数字可解释：

- 破线约束是 TPOT → 渐进型：decode 侧排队累积，TTFT 全程远低于门槛；
- 破线约束是 TTFT 且越过边界后 p90 跳一档 → 阶跃型：prefill 实例数决定，属队列模型正常表现。

agentic 不出「最大达标并发」这个点：它给的是各并发档在固定时长窗口下的吞吐与延迟分布，
破线判据同定长（p90 TTFT ≤ 10 s、p90 TPOT ≤ 30 ms），但要注明档位对应的是 `duration_seconds`
窗口而不是固定请求数，且先过 `submission_valid` 门。

## 交付物

| 内容 | 位置 |
| --- | --- |
| 正式报告 | `outputs/report_<tag>.md`（`summarize.py` 生成） |
| 逐档明细 | `outputs/perf/<case>/details/.../standard_isl*_osl*_p*_c*.json` |
| agentic 结果 | `outputs/agentic/<case>/results_*.json` + `acb.log`（含完整 aiperf 命令） |
| 打屏日志 | `logs/<case>_<tag>.log` 与 `.clean.log` |
| 复测数据 | `outputs/retest2/<case>_c<CONC>/` |
| 校验产物 | `logs/audit_rows.tsv`、`logs/audit_issues.txt` |

报告里的每个数值都应能追溯到上面某个 JSON，不做人工转录。

## 参考

- `references/fields.md` —— `target` 段逐字段说明、tokenizer 拷贝、环境变量
- `references/runbook.md` —— 取点公式、seed 规则、产物结构、异常处置
- `references/agentic.md` —— agentic 专章：aiperf 环境、语料两段式与 bake 契约、字段表、命令、判读、踩坑
- `references/agentic-reference-run.md` —— 2026-10-31 六档实测基线：环境、原始指标、SLO 破线位置、读表陷阱
- `assets/agentic-kit/` —— 跑通过的 agentic 配置、六档原始结果与 `acb.log`、bake/probe 脚本
- `assets/acb-src/` —— ACB 侧 agentic 源码副本（`hf_cache.py` 可独立跑 bake/verify；`agentic_parser.py`/`modes.py` 为只读参考）
- `D:/sugon/_assets/acb-agentic/` —— 95MB 语料包 + 139 个离线 wheel（225MB），不在 skill 仓库内，由 `agentic_assets.sh --info` 定位
