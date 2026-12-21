# 三个数据集：来源、结构、口径

## 一览

| 数据集 | pack 名 | 来源 | 规模 | few-shot | split | 判分 |
| --- | --- | --- | ---: | ---: | --- | --- |
| GSM8K | `gsm8k` | AI-ModelScope/gsm8k（原 openai/gsm8k） | 1319 | 4 | test | rule：抽最终数字比对 |
| MMLU-Pro | `mmlu_pro` | TIGER-Lab/MMLU-Pro | 12032 | 5 | test | rule：`ANSWER: X` 大写字母匹配 |
| DeepSWE | 非 pack | datacurve/DeepSWE（113 道 Harbor 任务） | 113 | — | — | 逐题 `verifier/reward.json` |

ACB 的 `inference_acc` 通过 evalscope 的 `run_task` 跑前两个；DeepSWE 走 ACB 的 `deepswe` 后端（容器 + pier），两者不是同一条链路。

### DeepSWE 的「数据集」长什么样

113 道题 = 113 个目录，每题目录：

```
src/tasks/<task-id>/
├── task.toml            # schema_version 1.3；[task] [metadata] [verifier] [agent] [environment]
├── instruction.md       # agent 看到的 prompt
├── environment/         # 复现该题预构建镜像的 Dockerfile
├── tests/               # verifier 入口 + held-out 测试
└── solution/            # 参考解，判分时不使用
```

`task.toml` 里几个决定行为的字段（以 `abs-module-cache-flags` 为例）：

| 字段 | 值 | 含义 |
| --- | --- | --- |
| `metadata.base_commit_hash` | 上游仓库 commit | 判分前把 agent 的提交以 patch 形式打到干净容器 |
| `verifier.network_mode` | `no-network` | 判分阶段断网，联网行为不算分 |
| `verifier.environment_mode` | `separate` | v1.1 起判分在独立环境（Harbor verifier env），需 pier > 0.3.0 |
| `verifier.timeout_sec` | 1800 | 单题判分超时 |
| `artifacts` | `["/logs/artifacts/model.patch"]` | 分数链路的核心产物：agent 的 patch |

每题判分产出：`verifier/{reward.json, ctrf.json, test-stdout.txt, run.log, reports/}`。取分只认 `reward.json` 的 `reward`（0/1），`ctrf.json` 用来看失败原因。

**113 个题各自依赖一个预构建基础镜像**（`public.ecr.aws/d3j8x8q7/swe-bench-202605:<hash>-v1.1`，清单在场地 `images.txt`），必须提前拉好。所以 DeepSWE 的「数据集准备」等同于「场地部署」，见 `deepswe-deploy.md`。

## ACB 支持的全部 pack 与样本数

`aiclusterbench/benchmarks/end_to_end/common/datasets/pack_registry.py` 里登记：

| pack | 样本 | 说明 |
| --- | ---: | --- |
| `gsm8k` | 1319 | 小学数学应用题 |
| `mmlu_pro` | 12032 | 14 学科、10 选项 |
| `gpqa_diamond` | 198 | 专家级科学单选题 |
| `bfcl_v3` | 4441 | function calling |
| `swe_bench_verified_agentic` | 500 | 需要 Docker daemon + 500 个实例镜像 |

`dataset:` 写 pack 名，不要写 evalscope 的注册名——两者当前 1:1，但映射表在 `dataset_map.py` 里单独维护，写 pack 名才是稳定写法。

## 离线 pack 的结构

```
acc-packs/
└── gsm8k/
    ├── pack.json                      元数据：source / split / few_shot_num / samples
    └── data/datasets/
        └── AI-ModelScope_gsm8k-9dd48924ed885d8e86698652e700f7a3/
            ├── data-00000-of-00001.arrow
            ├── dataset_info.json
            └── state.json
```

- `pack.json` 的 `samples` 必须与配置里写的样本数一致；`precheck.sh` 就核这个。
- 目录名是 `<org>_<name>-<hash>`（HF 缓存命名），改名会导致 evalscope 找不到。
- `dataset_path` 指向 **pack 的父目录**（即 `acc-packs`），不是某个 pack 本身。ACB 默认 `/workspace/datasets`，容器外跑必须显式配。

重建（需要联网环境）：

```bash
python -m aiclusterbench.benchmarks.end_to_end.common.datasets.pack_manager \
  --dataset gsm8k --output dist/packs
# 默认从 ModelScope 拉；换 hub 用 --dataset-hub
```

## MMLU-Pro 的截断问题（决定 max_tokens 的关键数据）

MMLU-Pro 单题输入 + 5-shot 示例本身就长，官方推荐给到 32K 以上。本集群实测（12032 题、16K 上限）：

| 指标 | 值 |
| --- | ---: |
| 整体截断率 | 14.38% |
| engineering | 30.03% |
| law | 24.16% |
| 16K 档总分 | 79%~80% |

被截断的题拿不到 `ANSWER: X`，rule 判分直接算错，所以**16K 档的分数不是模型能力，是配置问题**。128K 档同一模型 87.81%，差的 8 个点几乎全部来自这里。

## 生成参数为什么是现在这套

| 数据集 | 参数 | 原因 |
| --- | --- | --- |
| GSM8K | 16384 / T=0.0 / batch 16 / 无 thinking | 数学题开 thinking 会顶满推理预算，实测 47 条后 32 并发全部卡死 |
| MMLU-Pro | 128000 / T=1.0 / top_p .95 / thinking + `reasoning_effort=max` / stream / batch 32 / timeout 1800 | greedy 下模型过度思考陷入循环（单题 160 s+，300 s 超时把整轮跑挂）；改采样 + 流式后单题 7~11 s 且稳定收 `ANSWER: X` |
| DeepSWE | c=4 / 单题 10800 s / 整轮 691200 s | 单题约 40 min；c=2 是实测"零串题"的取值，提到 c=4 后若出现成组零分，按串题排查（见 pitfalls） |

`reasoning_effort: max` 与 `enable_thinking: true` 是放在 `generation_config.extra_body.chat_template_kwargs` 里透传给服务端的，不是 evalscope 自己的字段。

## 分数在哪（三个不同的地方）

| 数据集 | 权威文件 | 字段 | 不可用的地方 |
| --- | --- | --- | --- |
| GSM8K | `outputs/acc/ACC-01/results_<ts>.json` | `benchmarks[0].performance.accuracy` | — |
| MMLU-Pro | `outputs/acc/ACC-02/runs/<tag>/evalscope/<ts>/reports/<model>/mmlu_pro.json` | `score` | ACB 层 `results_*.json`：`status=failed`、无 `performance` |
| DeepSWE | `runs/<tag>/results/<ts>/details/deep_swe/<task>/jobs/<ts>/verifier/reward.json` | `reward`（0/1） | ACB 面板 `passed`（只看退出码） |

GSM8K 的 `performance` 还带 `ci99_lower` / `ci99_upper`，报数时一起给出更能说明波动范围（1319 题、99% CI 约 ±1.1 pt）。

## 耗时参考（batch 如上，DeepSWE 为 c=4）

| 数据集 | 耗时 | 备注 |
| --- | --- | --- |
| GSM8K | 12 min | 742 s 实测 |
| MMLU-Pro | ~17 h | 12032 题 × 7~11 s / batch 32 |
| DeepSWE | ~19 h | 113 题 × 约 40 min / c=4（c=2 时约 36 h） |
