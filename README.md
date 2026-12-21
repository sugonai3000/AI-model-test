# 大模型推理部署与评测

从 [集群接入](01-access/cluster-access/SKILL.md) 和 [环境预检](02-environment/inference-preflight/SKILL.md) 开始，按模型选择部署方案，再进行 [服务巡检](04-ops/sglang-pd-health/SKILL.md)、[模型评测](05-tests) 和 [报告整理](06-reports/inference-report/SKILL.md)。

## [03-models](03-models) · 模型适配

点击模型查看部署步骤，点击权重查看版本与配置。下表列出仓库提供的方案，具体环境的复测状态见页末维护清单。

| 模型 | 权重与量化 | 推理框架 | 运行环境与部署方式 |
|---|---|---|---|
| [DeepSeek V4.1 Flash-1017](03-models/deepseek-v41-deploy/SKILL.md) | [FP8 W8A8](03-models/deepseek-v41-deploy/references/compatibility.md) | SGLang | Docker / Kubernetes · 1P1D，4 节点 16 卡 |
| [GLM-5.3](03-models/glm53-deploy/SKILL.md) | [FP8 W8A8](03-models/glm53-deploy/references/compatibility.md) | SGLang | Docker · [3P1D 示例](03-models/glm53-deploy/fp8/assets/nodes.example.tsv)，10 节点 40 卡 |
| [GLM-5.3](03-models/glm53-deploy/SKILL.md) | [W4A8](03-models/glm53-deploy/references/compatibility.md) | SGLang | 3P1D · [自动编排与验收](03-models/glm53-deploy/w4a8/README.md)，已有 11 个 Pod |
| [Kimi K2.6](03-models/kimi26-deploy/SKILL.md) | [W4A16](03-models/kimi26-deploy/references/compatibility.md) | SGLang | Docker · 单机 8 卡，TP8 |
| [Qwen3.6-35B-A3B](03-models/qwen36-deploy/SKILL.md) | [FP8](03-models/qwen36-deploy/references/compatibility.md) | SGLang | 已有推理环境 · 默认单卡，可调整 TP |
| [Step5](03-models/step5-deploy/SKILL.md) | [FP8 W8A8](03-models/step5-deploy/references/compatibility.md) | vLLM | Docker · 4 节点 16 卡混部，TP4 / DP4 / EP16 |

P 表示预填充实例，D 表示解码实例，TP 表示张量并行度。GLM-5.3 另提供 [Kubernetes 2P1D 示例](03-models/glm53-deploy/pd/scripts/up.sh)，使用前核对现场权重与镜像。

## 评测工具

[EvalScope 精度评测](05-tests/evalscope-accuracy/SKILL.md) · [AISBench 数据准备](05-tests/aisbench/SKILL.md) · [vLLM Bench 性能与稳定性](05-tests/vllm-bench/SKILL.md) · [AIClusterBench 集群评测](05-tests/aiclusterbench/SKILL.md)

## 使用与协作

按任务选择下表入口。部署前请阅读 [操作约束](AGENTS.md)，替换账号占位符，核对现场镜像、地址和资源归属。配置仍包含历史内网信息。脚本数仅统计各目录中的 Shell 和 Python 文件。

[协作指南](CONTRIBUTING.md) · [变更记录](CHANGELOG.md) · [数据集](07-datasets/README.md) · [性能优化](08-optimization/README.md) · [故障案例](09-troubleshooting/README.md)

使用 Python 3.12、Git 和 Bash。在仓库根目录运行以下命令，独立包生成于 dist 目录，内含操作规范与声明的公共工具。镜像、权重和运行环境由现场提供。

~~~bash
python -m pip install -r tools/requirements.txt
python tools/statistics.py
python tools/package.py
~~~

<!-- inventory -->

<details>
<summary>维护清单 · 13 个 Skill · 5 个模型入口 · 0 个版本附有复测记录</summary>

pending 表示当前打包版本待复测。脚本数仅统计各技能目录内的 Shell 与 Python 文件。

| 分类 | Skill | 版本 | 脚本 | 维护人 | 随包验证 |
|---|---|---|---:|---|---|
| 01-access | [cluster-access](01-access/cluster-access/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 02-environment | [inference-preflight](02-environment/inference-preflight/SKILL.md) | 1.0.0 | 1 | 待认领 | pending |
| 03-models | [deepseek-v41-deploy](03-models/deepseek-v41-deploy/SKILL.md) | 1.0.0 | 4 | 待认领 | pending |
| 03-models | [glm53-deploy](03-models/glm53-deploy/SKILL.md) | 1.1.0 | 40 | 待认领 | pending |
| 03-models | [kimi26-deploy](03-models/kimi26-deploy/SKILL.md) | 1.0.0 | 2 | 待认领 | pending |
| 03-models | [qwen36-deploy](03-models/qwen36-deploy/SKILL.md) | 1.0.0 | 1 | 待认领 | pending |
| 03-models | [step5-deploy](03-models/step5-deploy/SKILL.md) | 1.0.0 | 5 | 待认领 | pending |
| 04-ops | [sglang-pd-health](04-ops/sglang-pd-health/SKILL.md) | 1.0.0 | 1 | 待认领 | pending |
| 05-tests | [aiclusterbench](05-tests/aiclusterbench/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 05-tests | [aisbench](05-tests/aisbench/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 05-tests | [evalscope-accuracy](05-tests/evalscope-accuracy/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 05-tests | [vllm-bench](05-tests/vllm-bench/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 06-reports | [inference-report](06-reports/inference-report/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |

</details>
