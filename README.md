# 大模型推理部署与评测

在有终端权限的 AI 中打开完整仓库，或从 [构建记录](https://github.com/sugonai3000/AI-model-test/actions/workflows/quality.yml) 选择 main 的成功构建，下载对应模型的独立包并解压。独立包已包含公共工具。现场提供镜像、权重和已分配的资源。

> 读取 glm53-deploy 的 SKILL.md，在已分配的 Kubernetes Pod 上部署 GLM-5.3 W4A8 3P1D。自动检查环境和配置，启动后验证推理，返回服务地址和结果。不要影响其他任务。

## [03-models](03-models) · 模型适配

点击模型查看部署步骤，点击权重查看版本与配置。下表列出仓库提供的方案，具体环境的复测状态见页末维护清单。

| 模型 | 权重与量化 | 推理框架 | 运行环境与部署方式 |
|---|---|---|---|
| [DeepSeek V4.1 Flash-1017](03-models/deepseek-v41-deploy/SKILL.md) | [FP8 W8A8](03-models/deepseek-v41-deploy/references/compatibility.md) | SGLang | [Docker / Kubernetes](03-models/deepseek-v41-deploy/fp8/scripts) · 1P1D，4 节点 16 卡 |
| [GLM-5.3](03-models/glm53-deploy/SKILL.md) | [FP8 W8A8 / W4A8](03-models/glm53-deploy/references/compatibility.md) | SGLang | [Docker](03-models/glm53-deploy/fp8/docker) · 3P1D，Kubernetes · [2P1D](03-models/glm53-deploy/fp8/k8s) / [3P1D](03-models/glm53-deploy/w4a8/README.md) |
| [Kimi K2.6](03-models/kimi26-deploy/SKILL.md) | [W4A16](03-models/kimi26-deploy/references/compatibility.md) | SGLang | [Docker](03-models/kimi26-deploy/w4a16/docker/scripts) · 单机 8 卡，TP8 |
| [Qwen3.6-35B-A3B](03-models/qwen36-deploy/SKILL.md) | [FP8](03-models/qwen36-deploy/references/compatibility.md) | SGLang | [已有推理环境](03-models/qwen36-deploy/fp8/sglang/scripts) · 默认单卡，可调整 TP |
| [Step5](03-models/step5-deploy/SKILL.md) | [FP8 W8A8](03-models/step5-deploy/references/compatibility.md) | vLLM | [Docker](03-models/step5-deploy/fp8/docker/scripts) · 4 节点 16 卡混部，TP4 / DP4 / EP16 |

P 表示预填充实例，D 表示解码实例，TP 表示张量并行度。使用前核对现场权重与镜像。

## 集群接入、预检与巡检

| 环节 | 功能 |
|---|---|
| [01 集群接入](01-access/cluster-access/SKILL.md) | SSH、跳板机与 WebShell 落点核验、传输与摘要校验 |
| [02 环境预检](02-environment/inference-preflight/SKILL.md) | Docker / Kubernetes 状态、镜像、挂载、权重、设备与 TCP 带宽 |
| [04 服务巡检](04-ops/sglang-pd-health/SKILL.md) | Router 注册、Worker 健康、模型 ID、DCU 采样与日志定位 |

## 评测工具

| 工具 | 适用任务 | 入口 |
|---|---|---|
| [EvalScope](05-tests/evalscope-accuracy/SKILL.md) | 单次推理性能、精度评测与复核 | [perf.sh](05-tests/evalscope-accuracy/scripts/perf.sh) · [run.py](05-tests/evalscope-accuracy/scripts/run.py) · [官方资料](https://evalscope.readthedocs.io/zh-cn/latest/) |
| [AISBench](05-tests/aisbench/SKILL.md) | 单次压力测试、GSM8K 定长造数与校验 | [perf.sh](05-tests/aisbench/scripts/perf.sh) · [gen_gsm8k.py](05-tests/aisbench/scripts/gen_gsm8k.py) · [官方资料](https://github.com/AISBench/benchmark) |
| [vLLM Bench](05-tests/vllm-bench/SKILL.md) | 单次随机数据性能测试 | [run_vllm_bench.sh](05-tests/vllm-bench/scripts/run_vllm_bench.sh) · [官方资料](https://docs.vllm.ai/en/stable/cli/bench/serve/) |
| [AIClusterBench](05-tests/aiclusterbench/SKILL.md) | 集群性能用例生成、复测与结果审计 | [cases.yaml](05-tests/aiclusterbench/scripts/cases.yaml) |

## 数据集与报告

[魔搭下载](07-datasets/dataset-download/SKILL.md) · [随机合成与 AISBench](07-datasets/dataset-synthesis/SKILL.md)

[数据集登记与 JSONL 校验](07-datasets/README.md) · [报告生成](06-reports/inference-report/SKILL.md) · [输入示例](06-reports/inference-report/example.csv)

在报告目录安装 requirements.txt 后执行 `python report.py example.csv demo-output`，查看示例 Excel 和 HTML。示例数字不代表实测性能。

## 使用与协作

按任务选择下表入口。部署前请阅读 [操作约束](AGENTS.md)，替换账号占位符，核对现场镜像、地址和资源归属。配置仍包含历史内网信息。

[协作指南](CONTRIBUTING.md) · [变更记录](CHANGELOG.md) · [数据集](07-datasets/README.md) · [性能优化](08-optimization/README.md) · [故障案例](09-troubleshooting/README.md)

<details>
<summary>维护者本地打包</summary>

使用 Python 3.12、Git 和 Bash。在仓库根目录运行以下命令，独立包生成于 dist 目录，内含操作规范与声明的公共工具。镜像、权重和运行环境由现场提供。

~~~bash
python -m pip install -r tools/requirements.txt
python tools/statistics.py
python tools/package.py
~~~

</details>

<!-- inventory -->

<details>
<summary>维护清单 · 15 个 Skill · 5 个模型入口 · 0 个版本附有复测记录</summary>

pending 表示当前打包版本待复测。

| 分类 | Skill | 版本 | 随包验证 |
|---|---|---|---|
| 01-access | [cluster-access](01-access/cluster-access/SKILL.md) | 1.2.0 | pending |
| 02-environment | [inference-preflight](02-environment/inference-preflight/SKILL.md) | 1.2.0 | pending |
| 03-models | [deepseek-v41-deploy](03-models/deepseek-v41-deploy/SKILL.md) | 1.3.0 | pending |
| 03-models | [glm53-deploy](03-models/glm53-deploy/SKILL.md) | 1.4.0 | pending |
| 03-models | [kimi26-deploy](03-models/kimi26-deploy/SKILL.md) | 1.2.0 | pending |
| 03-models | [qwen36-deploy](03-models/qwen36-deploy/SKILL.md) | 1.2.0 | pending |
| 03-models | [step5-deploy](03-models/step5-deploy/SKILL.md) | 1.3.0 | pending |
| 04-ops | [sglang-pd-health](04-ops/sglang-pd-health/SKILL.md) | 1.2.0 | pending |
| 05-tests | [aiclusterbench](05-tests/aiclusterbench/SKILL.md) | 1.1.0 | pending |
| 05-tests | [aisbench](05-tests/aisbench/SKILL.md) | 1.2.0 | pending |
| 05-tests | [evalscope-accuracy](05-tests/evalscope-accuracy/SKILL.md) | 1.2.0 | pending |
| 05-tests | [vllm-bench](05-tests/vllm-bench/SKILL.md) | 1.2.0 | pending |
| 06-reports | [inference-report](06-reports/inference-report/SKILL.md) | 1.1.0 | pending |
| 07-datasets | [dataset-download](07-datasets/dataset-download/SKILL.md) | 1.0.0 | pending |
| 07-datasets | [dataset-synthesis](07-datasets/dataset-synthesis/SKILL.md) | 1.0.0 | pending |

</details>
