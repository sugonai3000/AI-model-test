---
name: acb-accuracy-suite
description: 用 ACB（AIClusterBench，acb exec -b inference_acc）在 GPU 超节点上跑推理精度测试，一套流程覆盖 GSM8K、MMLU-Pro、DeepSWE 三个数据集：环境自检 → 离线 benchmark pack → 参数化下发 → 按数据集各自的口径取分 → 归档成可复算的交付包。适用于要给出模型准确率、复现历史分数、给新模型做精度回归、排查「分数偏低/跑挂/分数不知道从哪取」、以及把一轮精度测试整理成交付物的场景。触发词：精度测试、推理精度、准确率、accuracy、GSM8K、MMLU-Pro、MMLU、DeepSWE、inference_acc、evalscope、跑分、精度回归。
agent_created: true
---

# 推理精度测试（ACB · GSM8K / MMLU-Pro / DeepSWE）

## 这个 skill 解决什么

精度测试的难点不在"怎么调用 ACB"，而在这三件事：

1. **分数在哪个文件里，每个数据集都不一样。** GSM8K 在 ACB 的结果 JSON，MMLU-Pro 在 evalscope 的报告 JSON，DeepSWE 在逐题 `reward.json`。取错地方不会报错，只会得到一个看起来合理、其实是 79% 或 failed 的假数。
2. **三个数据集的生成参数必须各配一套，混用会直接跑挂。** GSM8K 开 thinking 会卡死；MMLU-Pro 用 greedy 会陷入循环；MMLU-Pro 用 16K 会截断 14% 的题直接判错。
3. **集群里没有外网，数据集必须预先做成离线 pack。** 临场让 evalscope 去 HF 拉，必然超时。

参数、坑、口径这三件事都沉淀在本 skill 里，脚本只做翻译和编排。

## 三条铁律

1. **分三个地方取分，不许串用。** 见下表。MMLU-Pro 的 ACB 层 JSON 常年是 `status=failed`、无 `performance` 字段——从那里取分就是编数。
2. **参数不要跨数据集"统一"。** `acc_cases.yaml` 里每个 case 的参数是实测出来的，改之前先读 `references/pitfalls.md` 对应小节。
3. **DeepSWE 只认 `verifier/reward.json`。** ACB 面板的 `passed` 只看进程退出码；`reward=0 且 patch=0 字节` 是运行期故障，必须重跑，算进模型分就是错的。

## 三个数据集速查

| 用例 | 数据集 | 规模 | 关键参数 | 分数取自 | 耗时 |
| --- | --- | ---: | --- | --- | --- |
| ACC-01 | GSM8K | 1319 | 16K / greedy / batch 16 / **禁 thinking** | ACB `results_*.json` → `performance.accuracy` | ~12 min |
| ACC-02 | MMLU-Pro | 12032 | 128K / T=1.0 / top_p .95 / **开 thinking + 流式** / batch 32 | evalscope `reports/<model>/mmlu_pro.json` → `score` | ~17 h |
| ACC-03 | DeepSWE | 113 | c=4 / 单题超时 10800 s / agentic 容器 | 逐题 `verifier/reward.json`（汇总 `summary.csv`） | ~19 h |

实测基准值与环境指纹见 `references/baseline-20261110.md`；数据集来源、pack 结构、few-shot 与口径细节见 `references/datasets.md`。

## 流程

把 `scripts/`、`assets/acc_cases.yaml` 拷到工作区后，全程在工作区根目录执行。

### 第 0 步：环境（先能 import，再谈跑）

```bash
bash scripts/precheck.sh          # 只读自检，任一项 FAIL 就别下发
```

`acb` 不在 PATH 时三条路：进带 ACB 的容器跑（推荐）；`export PYTHONPATH=<aiclusterbench 源码>` 后 `pip install -e` 它；或用 `ACB=<绝对路径>`。精度另外需要 `evalscope==1.8.0`（ACB 的 `inference_acc` 后端直接调它的 `run_task`）。

`precheck.sh` 会核对：执行节点、acb 版本、`import aiclusterbench/evalscope`、端点 `/v1/models` 是否 200 且模型 id 匹配、离线 pack 是否在且样本数与配置一致、DeepSWE 的 docker/题目数/镜像/dockercfg。

### 第 0.5 步：执行节点（自动，不用手动选）

`scripts/exec_host.sh` 先看本机 `docker info`：通就在本机跑；不通就依次探测 `DOCKER_HOSTS`（默认 `p5c4`）的 `docker info`，谁能用就把整条 acb/docker 命令 `ssh` 过去执行。因为 `/public/home` 是共享存储，**工作目录、题目路径、产物目录都不用改**，只有 daemon 换了。

| 写法 | 行为 |
| --- | --- |
| 默认（`EXEC_HOST=auto`） | 本机可用则本机，否则自动 `ssh p5c4` |
| `--host p5c4` / `EXEC_HOST=p5c4` | 强制该节点，连不上直接报错 |
| `--host local` | 强制本机；本机没 docker 时 DeepSWE 必然失败，脚本会提示 |

登录节点 bastion 上 `USER` 不在 docker 组（`docker.sock` 是 `root:docker 660`），所以历史几轮都跑在 p5c4；现在这条路径是自动的。环境各部件在哪、哪些能拷走、哪些只能在集群上，见 `references/env-inventory.md`。

**跑 DeepSWE 还要多一层部署**：runner 镜像、113 个每题基础镜像预拉、出口代理、docker 权限。这些查不齐，现象是「整轮起不来」或「成片零分」，不是分数偏低。部署步骤、镜像清单与容量判断见 `references/deepswe-deploy.md`；登录节点 bastion 上 `USER` 不在 docker 组，必须在有权限的节点（历史为 p5c4）执行。

### 第 1 步：准备离线数据集（只需一次）

pack 结构是 `pack.json` + `data/datasets/<org_name-hash>/{*.arrow,dataset_info.json,state.json}`。集群里现成的在 `/public/home/USER/1030/acc-packs`（gsm8k、mmlu_pro）。

需要重建/新增时，在**能联网**的环境里跑 ACB 自带的 pack manager：

```bash
python -m aiclusterbench.benchmarks.end_to_end.common.datasets.pack_manager \
  --dataset gsm8k --output dist/packs
```

支持的 pack（含样本数）：`gsm8k 1319` / `mmlu_pro 12032` / `gpqa_diamond 198` / `bfcl_v3 4441` / `swe_bench_verified_agentic 500`。DeepSWE 不是 pack，是题目目录（`src/tasks/<task>/{task.toml,instruction.md,environment/,tests/}`），它的「数据集准备」等于**场地部署**：113 题目录 + 113 个每题基础镜像 + runner 镜像，见 `references/deepswe-deploy.md`。

### 第 2 步：下发

```bash
bash scripts/run_acc.sh --all --tag 20261112            # 三个都跑
bash scripts/run_acc.sh --case ACC-01 --tag final       # 只跑 GSM8K
bash scripts/run_acc.sh --case ACC-02 --limit 20 --tag smoke   # 冒烟 20 条
bash scripts/run_acc.sh --all --dry-run                 # 只打印命令（含 ssh 前缀）
bash scripts/run_acc.sh --all --host p5c4               # 指定执行节点
```

长任务用 tmux 挂住（MMLU 17 h、DeepSWE 36 h）。`run_acc.sh` 会先让 `gen_config.py` 把 `acc_cases.yaml` 翻成 `configs_acc/<ID>.yaml`，再按 backend 分派：`evalscope` 走 `acb exec -b inference_acc`，`deepswe` 走 `docker run ... acb run`。产物：`logs/<ID>_<tag>.log`、`logs/run_index_<tag>.tsv`、`outputs/acc/<ID>/`。

**判成败看结果里的 `status`，不看 rc** —— ACB 的 benchmark 失败仍可能返回 0。

### 第 3 步：取分

```bash
python3 scripts/score.py --all --root outputs/acc
python3 scripts/score.py --run outputs/acc/ACC-01 --dataset gsm8k
```

`score.py` 会自动识别数据集类型并走对应口径，同时把 DeepSWE 的「未满分 / 需重跑 / 未出分」分开统计——`APPLY_FAILED`、`AGENT_KILLED(exit 137)`、`P2P_ALL_FAIL`、`EMPTY_PATCH` 属运行期故障，必须先重跑再算分。

### 第 4 步：归档

```bash
bash scripts/archive_acc.sh --dest dist/acc_20261112 --tag 20261112 --total 113 --tgz
```

按用例收成 `scripts/ + cases/ + ACC-xx/{config,logs,results} + SCORE.txt + score.json + README.md`，自动剔除 `predictions/*.jsonl`（MMLU 那份 3 GB）。

## 可覆盖的环境变量

| 变量 | 默认 | 用途 |
| --- | --- | --- |
| `CASES` | `./acc_cases.yaml` | 用例定义路径 |
| `PY` | `python3` | 跑 acb / 脚本的解释器 |
| `ACB` | `command -v acb` | acb 可执行文件 |
| `ACB_VIA_PY` | `0` | 置 1 时用 `$PY $ACB` 调用（acb 的 shebang 指向没装 evalscope 的解释器时用） |
| `ACB_SRC` | 空 | 设了就加进 `PYTHONPATH` |
| `OUTCFG` | `configs_acc` | 生成的 acb 配置目录 |
| `DEEPSWE_ROOT` | `/public/home/USER/1030/deepswe` | DeepSWE 题目与场地根 |
| `EXEC_HOST` | `auto` | 执行节点：`auto` / `local` / 主机名（如 `p5c4`） |
| `DOCKER_HOSTS` | `p5c4` | auto 模式下的候选节点，空格分隔，按序探测 |

用例侧的端点/模型/pack 路径/docker 参数都在 `acc_cases.yaml` 里，改一处即可，脚本不硬编码。

## 故障速查

| 症状 | 先查 |
| --- | --- |
| GSM8K 跑到 40 多条后并发全卡死 | 是不是加了 `enable_thinking` / `reasoning_effort` |
| MMLU-Pro 单题 160 s+ 然后整轮超时 | `temperature` 是不是 0（greedy 会陷入循环），要 T=1.0 + top_p .95 + 流式 |
| MMLU-Pro 只有 79~80% | `max_tokens` 是不是 16K 档，先看截断率（`references/datasets.md`） |
| MMLU-Pro 取分取不到 / 是 0 | 去 `reports/<model>/mmlu_pro.json` 取 `score`，不要取 ACB 层 JSON |
| `run_task` 报 Benchmark xxx not found | pack 名与 evalscope 注册名不一致，或 `dataset_path` 写错 |
| 数据集下载超时 | 集群无外网，必须用离线 pack |
| DeepSWE 一开跑就失败 / 容器起不来 | 当前节点无 docker 权限；默认会自动切 p5c4，若报「没有可用的 docker 节点」查 ssh 免密 |
| 提示「本次在本机执行但 docker 不可用」 | 用了 `--host local`，去掉它即自动改用 p5c4 |
| DeepSWE 某题 build 报 pull denied | 该题基础镜像没预拉，跑 `pull_images.sh`（共 113 个） |
| DeepSWE 起 4 路后集体网络创建失败 | Docker 地址池不足，扩 `default-address-pool` 或降并发 |
| DeepSWE 某题 reward=0 但轨迹在干活 | 看 `patch_bytes`：0 字节＝agent 没产出改动，重跑 |
| DeepSWE 多道不相干题同时零分 | 残留容器污染，清理 `__xxxxxxx-*` 后再跑 |
| 结果目录里没有 `performance` | 该轮失败了，看日志尾部与 `status`，别硬取 |

成因、实测数据与版本演进见 `references/pitfalls.md`。

## 相关技能

- `deepswe-acb-onepass`：DeepSWE 的深水区——串题哨兵、逐题分诊、断点补跑、归档合并。本 skill 只覆盖"能跑出分"，要处理复杂的 DeepSWE 事故走那个。
- `acb-infer-perf-test`：同一套 ACB 的**性能**测试（`inference_perf`），与精度是两条线，参数和判定完全不同。
- `glm53-pd-launch` / `glm53-router-faststart`：把被测服务拉起来。

## 文件清单

```
scripts/precheck.sh     只读自检（环境/pack/端点/场地）
scripts/gen_config.py   acc_cases.yaml → configs_acc/<ID>.yaml + manifest.tsv
scripts/run_acc.sh      统一下发入口（evalscope 直跑 / deepswe 走容器）
scripts/exec_host.sh    执行节点解析（本机无 docker 时自动 ssh 到 p5c4）
scripts/score.py        三口径取分（含 DeepSWE 故障分诊）
scripts/archive_acc.sh  归档成可复算交付包
assets/acc_cases.yaml   三用例参数单点定义（实测采用值）
references/runbook.md       逐步操作手册（含换模型、换端点、冒烟、重跑）
references/deepswe-deploy.md DeepSWE 环境部署（运行节点、runner 镜像、113 个基础镜像、代理、容量）
references/env-inventory.md  环境各部件在哪、多大、哪些能拷到本地、怎么重建
references/datasets.md      数据集来源/规模/pack 结构/截断与 few-shot
references/config-reference.md  acb 精度 yaml 字段与 CLI 说明
references/pitfalls.md      实测踩过的坑与处置
references/baseline-20261110.md  实测基准值与环境指纹
```
