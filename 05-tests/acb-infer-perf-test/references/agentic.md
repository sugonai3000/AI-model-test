# agentic 多轮回放（aiperf 引擎）

定长阶梯走 inferencex，agentic 走 **aiperf**，两套后端、两套前置条件。
本章只讲 agentic。定长部分的取点、seed、复测规则不适用于 agentic——
agentic 是固定时长窗口，不对应「每档 N 个请求」，也不参与 seed 隔离复测。

## 零、现成资产（不用再从零备语料）

本 skill 自带 `assets/agentic-kit/`（130 KB，2026-10-31 实跑产物）：

| 路径 | 内容 |
|---|---|
| `assets/agentic-kit/configs/` | 跑通过的 `agentic_cases.yaml`（1800 s）与 `agentic_smoke.yaml`（300 s），**实测参数，不是模板** |
| `assets/agentic-kit/results/TC-6.2-05/` | 正式跑六档原始 `results_*.json` + `acb.log`（含完整 aiperf 命令） |
| `assets/agentic-kit/results/TC-6.2-05S/` | 冒烟档原始产物 |
| `assets/agentic-kit/bake.sh`、`aiperf_probe.sh` | 原机上的 bake 脚本与手搓 aiperf 命令（排障用） |
| `assets/agentic-kit/corpus-manifest.txt` | 语料逐文件清单 |

语料包 95 MB（解开 1.1 GB）不在 skill 里，默认在 `D:/sugon/_assets/acb-agentic/`，
含 `agentic-hf-cache-256k.tar.gz` + `SHA256SUMS` + `corpus-manifest.txt`。
找不到时用 `ACB_AGENTIC_ASSETS=<目录>` 指过去。

```bash
cd <skill>/scripts
bash agentic_assets.sh --info              # 报告资产在哪
bash agentic_assets.sh --untar /data/hf    # 解包成 /data/hf/agentic-hf-cache
bash agentic_assets.sh --untar /data/hf --bake --python $VENV/bin/python
```

⚠️ **Windows 上解不了这个包**：`hub/snapshots/` 里是相对软链，没开发者模式的
MSYS/Git Bash 会报 `Cannot create symlink ... Operation not permitted`，解出来是残的。
语料只在 Linux 目标机上用——把 tar 传过去再解，本地只用 `--info` 或 `tar -tzf` 看清单。

基准数据与判读口径见 `references/agentic-reference-run.md`（六档实测表、两个会读错的坑）。

## 一、三样前置物

缺任何一样都跑不起来，且失败点都在开跑几分钟后，所以先备齐再发请求。

| 前置物 | 是什么 | 校验方式 |
|---|---|---|
| aiperf venv | `aiperf` CLI（实测 0.13.0），**必须带 `datasets`** | `$VENV/bin/aiperf --version`；`$VENV/bin/python -c "import datasets"` |
| HF_HOME 语料 | 原始快照 + `datasets` 预处理缓存，两段都要 | `verify` 打印 `393 rows (offline)` |
| tokenizer 目录 | 含 `tokenizer.json`/`tokenizer.model` 等 | 目录存在且不是空壳 |

`tokenizer_path` 和 `--model` 由 aiperf 自己按 HuggingFace 标识符解析：本地路径在**跑压测的那个环境里**
必须可见，不可见时报的是 `Repo id must be in the form 'namespace/repo_name'`——那是假象，真因是路径不可见。

## 二、语料：两段，缺一不可

HF 仓库 `semianalysisai/cc-traces-weka-062126-256k`（公开，无需鉴权），`train` split **393 行**，
是 256K 上下文过滤后的 Claude Code 多轮 trace。另有大变体 `semianalysisai/cc-traces-weka-062126`（全量，1.85 GB）。

`<HF_HOME>/` 布局：

```
hub/datasets--<org>--<name>/
    blobs/<sha>                 traces.jsonl 本体（256k 变体 568 MB）
    snapshots/<rev>/            指向 blobs 的相对软链，整目录搬，别拆
    refs/main
datasets/<org>___<name>/<config>/<version>/<hash>/
    *-train-0000N-of-0000M.arrow    预处理缓存
    dataset_info.json
```

- `hub/` = 原始快照，只负责「有原始数据」；
- `datasets/` = `datasets` 库的派生物，离线跑时**只认它**。

只给 `hub/` 的后果：跑几分钟后 `ConnectionError ... OfflineModeIsEnabled`。

### 关键约束：缓存必须由「读它」的解释器生

arrow 分片和 `dataset_info.json` 的 feature 类型都是 `datasets` 版本相关的。
在 A 机构建、拿到 B 机用，可能出现「能加载但字段被拍平」，消费端严格模型直接拒收。
所以换机器或换 `datasets` 版本后，**先 bake，别直接拷缓存用**。

```bash
export HF_HOME=/data/hf/agentic-hf-cache           # 指向解包出来的 agentic-hf-cache
PY=/data/aiperf-venv/bin/python                     # 必须是将来跑 aiperf 的那个解释器
# bake 脚本本 skill 自带副本（assets/acb-src/hf_cache.py，stdlib 顶层依赖，可独立跑）：
#   $PY assets/acb-src/hf_cache.py bake   --hf-home $HF_HOME ...
# 有 aiclusterbench 源码树时也可用树里的：
ACB=/path/to/xyzbench-master                        # aiclusterbench 源码根
BAKE=$ACB/aiclusterbench/benchmarks/end_to_end/common/datasets/hf_cache.py

$PY $BAKE bake   --hf-home $HF_HOME --repo semianalysisai/cc-traces-weka-062126-256k --expect-rows 393
$PY $BAKE verify --hf-home $HF_HOME --repo semianalysisai/cc-traces-weka-062126-256k --expect-rows 393
```

`bake` 会先删旧缓存重建（要保留原始 `datasets/` 先备份）。`inspect` 可查快照与缓存条目是否都在。

### 原始快照从哪来

- **有外网的机器**：`agentic_corpus.py`（同目录）负责 stage，产出可直接当 `HF_HOME`：
  ```bash
  python -m aiclusterbench.benchmarks.end_to_end.common.datasets.agentic_corpus \
      --variant 256k --dest /data/hf/agentic-hf-cache
  # 墙内加 --with-cache 顺手 bake；镜像见下
  ```
- **没有外网**：从任一已跑通的机器**整目录**拷 `agentic-hf-cache/`（1.1 GB，`hub/` 里是软链，用 `tar` 别用 `cp -L`），
  到目标机后重跑 bake。

墙内拉取：`export HF_ENDPOINT=https://hf-mirror.com`；镜像对大文件 302 到 xet CDN 会抖，
再补 `HF_HUB_DISABLE_XET=1`。

## 三、环境搭建

```bash
python3 -m venv /data/aiperf-venv
/data/aiperf-venv/bin/pip install aiperf==0.13.0 datasets==4.8.4
/data/aiperf-venv/bin/aiperf --version          # 期望 0.13.0
```

只需要这两样。aiperf 的 `--no-gpu-telemetry` 已由 ACB 固定传，不要再补 GPU 侧依赖。

### 离线 wheel 包（零外发机器走这条）

wheel 已经备好：**139 个，225 MB**，按 bastion 目标平台交叉下载（`manylinux2014_x86_64` +
`manylinux_2_28_x86_64` / `--python-version 3.12`），依赖树闭合，落位
`D:/sugon/_assets/acb-agentic/wheels-py312-linux/`（含 `SHA256SUMS` 与 `README.md`）。
找不到时用 `ACB_AGENTIC_WHEELS=<目录>` 指过去。

```bash
# 目标机上，全程 --no-index，零外网请求
python3 -m venv /data/aiperf-venv
/data/aiperf-venv/bin/pip install --no-index --find-links <wheels目录> aiperf==0.13.0 datasets==4.8.4
/data/aiperf-venv/bin/aiperf --version          # 期望 0.13.0
```

传包之前先跑预检（sha256 校验 + 解释器版本匹配 + dry-run 解析）：

```bash
bash agentic_setup.sh --check --wheels <wheels目录> --aiperf /data/aiperf-venv/bin/aiperf
```

**cp312 的二进制轮子（pandas/pyarrow/pydantic_core 等）对 Python 版本是硬匹配**——
bastion 必须是 3.12.x（上次实测在 `/usr/local/python3.12/bin/`）。不是 3.12 的话整包重下，别硬装。

**不要复用别人留下的 venv**。venv 与解释器路径绑定，解释器一搬家就全断：
现象是 `bash: .../bin/aiperf: cannot execute: required file not found`，
真因是 `bin/python3` 软链失效（`pyvenv.cfg` 记的 `home` 已不存在）。
补软链的前提是对 venv 目录有写权限；属主是别人的话只能重建。

## 四、配置字段

agentic 的键写在用例的 `agentic:` 段下，`gen_config.py` 会把它们平铺进 benchmark 段；
`isl`/`osl`/`prefix` 一律不传（trace 回放没有合成长度）。

| 键 | 默认 | 说明 |
|---|---|---|
| `duration_seconds` | 1800 | 计量窗口；场景硬下限 **900 s**，低于它必须同时给 `allow_short_duration: true`（此时 aiperf 标 `submission_valid: false`，只用于冒烟） |
| `warmup_requests_per_lane` | 10 | 按请求数预热，把前缀缓存压起来 |
| `warmup_grace_period` | 1800 | 预热总时长上限（预热 + 加压合计） |
| `trace_dataset` | `auto` | `auto` = 服务上下文 ≥ 256K 选全量、否则选 256k。也可写死别名（见下） |
| `max_context_length` | — | **远程服务必填**，取服务最大上下文；`auto` 靠它选语料 |
| `hf_home` | 继承 `$HF_HOME` | 语料根；不填又不设环境变量 → 退回 `~/.cache/huggingface`，离线机器必挂 |
| `corpus_offline` | `auto` | `always`/`never`/`auto`。无外网机器写 `always`，否则每次先花 ~85 s 重试 Hub 才回落到缓存 |
| `aiperf_cli` | 探测 | 显式指到 venv 的 `aiperf`；探测顺序见 `resolve_aiperf_cli` |
| `failed_request_threshold` | 0.01 | 失败率阈值，冒烟可放宽到 0.05 |
| `server_metrics_urls` | — | 多 worker 时逐 URL 给；agentic 的「服务已排空」卫兵读这个列表 |
| `sweep_state_reset` | `none` | `none`/`wait_idle`/`restart`，跨档清场策略 |

可用的 `trace_dataset` 别名（白名单，滚动别名会跨语料重建漂移，不要用）：

```
semianalysis_cc_traces_weka_062126              # 全量
semianalysis_cc_traces_weka_062126_256k         # 256K 过滤
+ 各日期戳的 with_subagents / 061326 / 061526 变体
```

## 五、ACB 实际发出的命令

排障时手跑这一条就能拿到未被 rich 框截断的完整报错（`$V` = venv 的 `bin`）：

```bash
export HF_HOME=<hf_home>; export HF_DATASETS_OFFLINE=1
export AIPERF_DATASET_CONFIGURATION_TIMEOUT=1800
export AIPERF_SERVICE_PROFILE_CONFIGURE_TIMEOUT=1800

$V/aiperf profile --scenario inferencex-agentx-mvp \
  --url http://<host:port> --endpoint /v1/chat/completions --endpoint-type chat \
  --model <served-model> --tokenizer <tokenizer_dir> --tokenizer-trust-remote-code \
  --streaming --concurrency <N> --benchmark-duration <s> \
  --random-seed 42 --stats-interval 30 \
  --trajectory-start-min-ratio 0.25 --trajectory-start-max-ratio 0.75 \
  --warmup-requests-per-lane <n> --warmup-grace-period <s> \
  --trace-idle-gap-cap-seconds 300 --failed-request-threshold <t> \
  --use-server-token-count --no-gpu-telemetry \
  --num-dataset-entries 393 --slice-duration 1.0 \
  --public-dataset <alias> --max-context-length <N> \
  --output-artifact-dir <out>
```

固定值不要改：`--random-seed 42` + 同一语料 = 跨芯片可比的字节级一致请求流，
`theoretical_cache_hit_rate` 才有横向可比性。`--num-dataset-entries 393` 与语料行数绑定。
`--benchmark-duration < 900` 时 ACB 会自动加 `--unsafe-override`。

## 六、产物与判读

产物落在 `outputs/agentic/<case>/`：`results_*.json`（acb 结构化）、`acb.log`（含完整 aiperf 命令）。

每档至少看四个字段：

| 字段 | 含义 | 异常信号 |
|---|---|---|
| `submission_valid` | 场景有效性门 | `false` + `submission_invalid_reasons` 有值 → 该档作废，不能当数据用 |
| `completed` | 计量窗口内完成请求数 | 为 0 → 整档无测量，吞吐/延迟块仍会导出（描述的是单个在飞请求），会读成「真结果」 |
| `failed_requests` | `error_summary` 计数求和 | 与 `failed_request_threshold` 对不上就是无效档 |
| `theoretical_cache_hit_rate` | 理论前缀命中上限（导出为百分数，需 /100） | 跨档比较应稳定；漂移说明语料/seed 变了 |

延迟族的字段映射：`ttft/itl/e2el` × `mean/median/p90/p99`。
TPOT 没有独立 tag，由 `output_token_throughput_per_user` 取倒数得到，
**分位要反向映射**：TPOT p90 = 1000 / (per-user p10)，TPOT p99 = 1000 / (per-user p99)。
注意 aiperf 用 `avg`/`p50`，不是 `mean`/`median`。

由此带出两个**必踩**的读表坑（实测数据见 `agentic-reference-run.md` 第四节）：

1. **`p99_tpot_ms` 不是尾部，是全表最乐观值**。实测冒烟档 `p90_tpot=25.5` 而 `p99_tpot=11.4`。
   判 SLO 只用 `p90_tpot_ms` / `mean_tpot_ms`，**永不引用 `p99_tpot_ms`**。
   报告里出现「p99 TPOT 11 ms」比均值还漂亮，就是分位读反了。
2. **`mean_tpot_ms` 会被离群值压塌**。实测 c=32 档 `mean_tpot=0.7` 而同档 `p90_tpot=40.3`，
   真因是少数请求只吐 1–2 token、per-user 吞吐被算成极大值。
   `mean_tpot < 5 ms` 且 `p90_tpot > 30 ms` 这个组合 = 均值已失效，以 p90 为准。

Server metrics 的键是原始 Prometheus 名，不同引擎不同名：

- vLLM：命中率 = `prefix_cache_hits.total` / `prefix_cache_queries.total`；KV 水位 `gpu_cache_usage_perc`
- SGLang：命中率 `sglang:cache_hit_rate`；水位 `sglang:token_usage`

导出里没有 `gpu_cache_hit_rate` 这种派生键，别去找。

## 七、现场坑（按踩坑成本排序）

| 现象 | 真因 | 处理 |
|---|---|---|
| `aiperf: cannot execute: required file not found` | venv 的 `bin/python3` 软链失效（解释器搬家） | 重建 venv，或确认对 venv 有写权限后补软链 |
| `pip` 报 cp312 轮子 `not a supported wheel on this platform` | 目标机 Python 不是 3.12（或 32 位） | `python3 -V` 先确认；不是就按 `--python-version` 重下整套 wheel，别硬装 |
| `ModuleNotFoundError: No module named 'datasets'` | venv 装 aiperf 时漏了 datasets | `$VENV/bin/pip install datasets==4.8.4`，bake 和跑都要它 |
| 跑几分钟后 `ConnectionError ... OfflineModeIsEnabled` | 只有 `hub/` 快照，没有 `datasets/` 缓存 | 用**将来读它的解释器**跑 `hf_cache.py bake` |
| `Repo id must be in the form 'repo_name'` | `--model`/`--tokenizer` 的本地路径在该环境不可见 | 把目录挂进跑压测的环境，或改用 Hub 标识符 |
| 每次开跑先卡 ~85 s | `corpus_offline: auto` 且环境没声明离线，先试探 Hub | 写 `corpus_offline: always` |
| `submission_valid: false` + `submission_invalid_reasons: ["unsafe_override"]` | `duration_seconds < 900`，ACB 自动补了 `--unsafe-override` | **冒烟属预期**（官方只跑 300 s）；正式跑必须 ≥ 900 s 且不出现该原因。按 `duration_below_floor` 去搜是搜不到的 |
| `auto` 选了全量语料却加载失败 | 机器上只 bake 了 256k 变体 | 要么 bake 全量，要么把 `trace_dataset` 写死成 256k |
| 某档 `completed: 0` 但导出里有延迟数字 | 窗口内无完成请求 | 该档作废，查是并发太高还是服务超时 |

## 八、冒烟与正式

1. 冒烟：`duration_seconds: 300` + `allow_short_duration: true` + `concurrency: [1]` + `failed_request_threshold: 0.05`。
   判据三条：`acb.log` 里能看到 aiperf 命令；`completed > 0`（参考值 15）；`profile_export_aiperf.json` 落盘。
   **`submission_valid` 只看正式档，冒烟必为 `false`/`unsafe_override`，属预期。**
2. 正式：1800 s，并发按 2ⁿ 逐档，每档独立 `output_dir`。
   **一档 30 min，六档实测 11838 s ≈ 3 h 17 min**，排计划按 3.5 h 留余量。
3. agentic 不出「最大达标并发」这个点，给的是**各并发档在固定窗口下的吞吐与延迟分布**；
   破线判据同定长（p90 TTFT ≤ 10 s、p90 TPOT ≤ 30 ms），但要标注档位对应的是 `duration_seconds` 窗口而非固定请求数。
   实测参考：`glm5.3-fp8` 上 c=16 双达标、c=32 两项同时破线（p90 TTFT 12018 ms / p90 TPOT 40.3 ms），
   完整六档表见 `agentic-reference-run.md`。

