# 大模型推理部署与评测

按任务选择下表入口。部署前请阅读 [操作约束](AGENTS.md)，替换账号占位符，核对现场镜像、地址和资源归属。配置仍包含历史内网信息。脚本数仅统计各目录中的 Shell 和 Python 文件。

[协作指南](CONTRIBUTING.md) · [变更记录](CHANGELOG.md) · [数据集](07-datasets/README.md) · [性能优化](08-optimization/README.md) · [故障案例](09-troubleshooting/README.md)

使用 Python 3.12、Git 和 Bash。在仓库根目录运行以下命令，独立包生成于 dist 目录，内含操作规范与声明的公共工具。镜像、权重和运行环境由现场提供。

~~~bash
python -m pip install -r tools/requirements.txt
python tools/statistics.py
python tools/package.py
~~~

## 维护清单

pending 表示当前打包版本待复测。历史部署情况见各模型的版本对照。

<!-- inventory -->

13 个 Skill · 5 个模型入口 · 0 个版本附有复测记录

| 分类 | Skill | 版本 | 脚本 | 维护人 | 随包验证 |
|---|---|---|---:|---|---|
| 01-access | [cluster-access](01-access/cluster-access/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 02-environment | [inference-preflight](02-environment/inference-preflight/SKILL.md) | 1.0.0 | 1 | 待认领 | pending |
| 03-models | [deepseek-v41-deploy](03-models/deepseek-v41-deploy/SKILL.md) | 1.0.0 | 4 | 待认领 | pending |
| 03-models | [glm53-deploy](03-models/glm53-deploy/SKILL.md) | 1.0.0 | 31 | 待认领 | pending |
| 03-models | [kimi26-deploy](03-models/kimi26-deploy/SKILL.md) | 1.0.0 | 2 | 待认领 | pending |
| 03-models | [qwen36-deploy](03-models/qwen36-deploy/SKILL.md) | 1.0.0 | 1 | 待认领 | pending |
| 03-models | [step5-deploy](03-models/step5-deploy/SKILL.md) | 1.0.0 | 5 | 待认领 | pending |
| 04-ops | [sglang-pd-health](04-ops/sglang-pd-health/SKILL.md) | 1.0.0 | 1 | 待认领 | pending |
| 05-tests | [aiclusterbench](05-tests/aiclusterbench/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 05-tests | [aisbench](05-tests/aisbench/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 05-tests | [evalscope-accuracy](05-tests/evalscope-accuracy/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 05-tests | [vllm-bench](05-tests/vllm-bench/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
| 06-reports | [inference-report](06-reports/inference-report/SKILL.md) | 1.0.0 | 0 | 待认领 | pending |
