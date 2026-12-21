---
name: deepswe-acb-onepass
description: 用 ACB（AIClusterBench）在 GPU 超节点上跑 DeepSWE 精度测试，并以「一次跑完全部题目且不串题」为目标交付可复现结果。适用于需要给出 DeepSWE 分数、复现历史得分、补跑中断或故障题目、排查「某题莫名零分 / 多题同时掉零」、判断零分是模型能力不足还是运行环境故障、以及把一轮测试整理成可交付存档的场景。触发词：deepswe、DeepSWE 精度、deepswe 测试、ACB 精度测试、inference_acc、串题、补跑题目、reward.json 判分。
agent_created: true
---

# DeepSWE 精度测试（ACB · 一次跑完不串题）

## 这个 skill 解决什么

DeepSWE 是 113 道 Harbor 格式 agentic coding 任务。用 ACB 的 `inference_acc` 跑它时，最大的风险**不是模型不行，而是结果不可信**：容器串题会让某题零分、空补丁故障会让明明能做的题零分、进程被杀会让整轮报废。任何一种都会让最终得分系统性偏低，而这个项目要求**结果可复现**。

因此这个 skill 的核心不是「怎么调用 ACB」，而是三件事：
1. 把「会污染运行」的残留状态拦在下发之前（门禁）
2. 运行全程盯着每个容器所属仓库对不对（哨兵）
3. 跑完把「模型能力不足」和「运行期故障」严格分开统计（分诊）

## 三条铁律

1. **不跑门禁不下发。** `preflight.sh` 不通过（残留 pier 容器 ≠ 0 或残留网络 ≠ 0）就直接终止，不要「先跑起来再说」。残留会直接导致串题。
2. **不挂哨兵不算有效运行。** 没有 `sentinel.sh` 在跑的那一轮，结果不可信，不管分数多好看。
3. **`reward=0` 必须分诊后再统计。** `apply_failed` / `exit 137` / `patch 0 字节` 三类是运行期故障，必须重跑，算进模型得分就是错的。

## 目录约定

```
$DEEPSWE_ROOT/                    默认 /public/home/USER/1030/deepswe
├── scripts/                      本 skill 的脚本（setup_project.sh 会拷进来）
├── src/tasks/                    113 道题（全量）
│   └── <task>/{task.toml,instruction.md,environment/,tests/}
├── src/tasks_rest<N>/            补跑子集（题目目录隔离，不要靠 sample_seed 取子集）
├── configs/*.yaml                ACB 配置
├── dockercfg/config.json         docker proxy 配置，挂进容器 /root/.docker
├── logs/
│   ├── deepswe-<tag>.log         ACB 主日志
│   ├── sentinel-<tag>.log        串题哨兵日志
│   ├── <tag>-runner.log          入口脚本日志（含 EXIT rc）
│   └── base_commit.map           题名 → base_commit 索引（哨兵首次运行自动生成）
└── runs/<tag>/                   结果目录，须与 config 的 output_dir 一致
    └── results/<ts>/details/deep_swe/<task>/jobs/<ts>/
        ├── agent/                轨迹 trajectory.json / mini-swe-agent.txt
        ├── artifacts/model.patch agent 补丁
        ├── verifier/reward.json  ★ 真分，唯一权威
        ├── verifier/test-stdout.txt
        └── trial.log
```

## 流程

### 第 0 步：判断是新场地还是已铺好

- `$DEEPSWE_ROOT/src/tasks` 下已有 113 个题目目录 → 直接进第 1 步
- 否则先铺场：`bash scripts/setup_project.sh <工作根目录> 113 <IP:PORT>`，然后按它打印的提示手动完成三件事（拉题目、放 docker proxy 配置、预拉镜像）

### 第 1 步：门禁

```bash
bash scripts/preflight.sh
```

检查残留 pier 容器/网络（必须为 0）、题目数是否等于期望、模型端点是否 200、磁盘。不通过会直接给出清理命令。

**清理时只删 pier 命名模式的，绝不 `docker system prune`** —— 集群是多人共用，prune 会删掉同事的容器。

### 第 2 步：正式跑（在 tmux 里）

```bash
cd $DEEPSWE_ROOT
tmux new -s onepass -d "bash scripts/run_onepass.sh ds113-c2.yaml ds113c2 runs/ds113_c2"
```

`run_onepass.sh` 按序执行：门禁 → 起哨兵 → `launch_acb.sh` 下发 → 停哨兵 → `verify_run.py` 自检。

参数：`<config.yaml> <tag> [outdir]`。**`outdir` 必须与 config 里的 `output_dir` 一致**，否则最后自检扫不到结果。

### 第 3 步：监控（交给用户自己看）

```bash
bash scripts/progress.sh ds113c2 runs/ds113_c2      # 一次性看板
tail -f logs/deepswe-ds113c2.log                    # 主日志
tail -f logs/sentinel-ds113c2.log                   # 哨兵
```

正常节奏（c=2 实测）：单题约 40 分钟，113 题约 36 小时。有题跑到 51 分钟属正常，`task_timeout_seconds=10800` 兜着。

**判断一轮是否正常结束**：看 `logs/<tag>-runner.log` 里 `EXIT rc=` 之前有没有 `ACB rc=`。只有 EXIT 没有 ACB，说明被外部中断。

### 第 4 步：分诊

```bash
python3 scripts/verify_run.py runs/ds113_c2/results/<ts> --total=113
```

输出三类：满分 / 未满分（真实能力差异）/ 需重跑（运行期故障）。退出码 1 表示存在需重跑的题。

分诊规则：

| 标记 | 含义 | 处置 |
|---|---|---|
| `APPLY_FAILED` | 补丁没应用到本题仓库，几乎都是串题 | 重跑 |
| `P2P_ALL_FAIL` | `p2p_total>0` 且 `p2p_passed==0`，典型串题特征 | 重跑 |
| `AGENT_KILLED` | `NonZeroAgentExitCodeError ... exit 137` | 重跑 |
| `AGENT_ERROR` | agent 其他异常退出 | 重跑 |
| `EMPTY_PATCH` | 补丁 0 字节且未满分，agent 压根没产出改动 | 重跑 |
| `missing_reward` / `no_trial` | 中断或未启动 | 补跑 |

### 第 5 步：补跑

把要补的题放进独立目录，改 config 的 `deep_swe_path` 指向它，然后：

```bash
tmux new -s rest -d "bash scripts/run_rest.sh ds10-rest.yaml rest10 runs/ds10_rest"
```

**补跑必须与主轮同 `task_concurrency`**，否则结果不可比。为了赶时间提到 c=4 会破坏复现性。

补跑脚本比主入口多了 EXIT trap 和哨兵 session 清理，就是为了应对中断。

### 第 6 步：归档

```bash
bash scripts/merge_rest.sh runs/ds10_rest runs/DELIVER_ds113_xxx final-113
```

逐题整目录替换并入交付目录 → 收日志和配置 → 重跑 `archive_run.py` 生成 `summary.csv`/`summary.json`/`MANIFEST.txt` → 打 `tar.gz + sha256`。旧的 summary 自动备份到 `_pre_merge_backup/`。

## 可覆盖的环境变量

脚本全部支持覆盖，默认值对应当前集群：

| 变量 | 默认 | 用途 |
|---|---|---|
| `DEEPSWE_ROOT` | `/public/home/USER/1030/deepswe` | 工作根目录 |
| `DEEPSWE_NTASKS` | `113` | 期望题目数，改数据集必须同步 |
| `DEEPSWE_API` | `http://1.2.3.4:9922` | 模型端点 |
| `DEEPSWE_TASKS` | `$DEEPSWE_ROOT/src/tasks` | 题目目录 |
| `MODEL_HOST` / `MODEL_PORT` | `1.2.3.4` / `9922` | 容器内 `--add-host local-vllm` |
| `EGRESS_PROXY` | `http://1.2.3.4:3128` | 集群出口代理 |
| `DEEPSWE_RUNNER_IMAGE` | `deepswe-runner:0.1` | ACB runner 镜像 |

## 故障速查

| 症状 | 先查 |
|---|---|
| 某题零分但轨迹看着在干活 | 是不是串题？看哨兵日志 + `apply_failed` |
| 多道不相干题同时零分 | 串题，多半是残留污染，门禁没做 |
| `reward=0` 且 `patch=0` | 空补丁故障，直接重跑 |
| `Unable to locate package squid` | `dockercfg` 没挂进去，或 `DOCKER_BUILDKIT=0` 被 export 到全局 |
| 日志断在 `starting task=` 且无 Traceback | 被外部中断，看 runner log 有没有 EXIT rc |
| `archive_run.py` 报 Permission denied | 结果目录是 root 建的，`cp -r` 成自己的目录再处理 |
| 分数偏低想提升 | 只重跑 C 档（partial < 0.93）的题，A 档重跑是浪费 |

详细成因、版本演进和实测数据见 `references/pitfalls.md`；换模型做回归对照拿 `references/baseline-113-20261109.md` 的数比。

## 交付物完整性自检

归档后必须能对上：题目目录数 = 113、`reward.json` 数 = 113、包内 `summary.csv` 与 `MANIFEST.txt` 存在。

```bash
ls $D/results/*/details/deep_swe | wc -l          # 113
find $D -name reward.json | wc -l                 # 113
tar tzf $D.tar.gz | grep -cE 'FINAL-REPORT|summary.csv|MANIFEST'
```
