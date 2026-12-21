# AI Model Test

本地脚本版。保留现场网络、路径、镜像和调优配置。按各模型 SKILL.md 操作。替换 __ACCOUNT__、__SSH_USER__、__CONTAINER_USER__、__REGISTRY_USER__，不同位置按实际账号分别填写。使用外部认证。先检查脚本中的特权容器、批量停止和清理操作，禁止直接对共享机器执行。

| Skill | 任务 |
|---|---|
| [cluster-access](01-access/cluster-access/SKILL.md) | 集群接入 |
| [inference-preflight](02-environment/inference-preflight/SKILL.md) | 推理环境预检 |
| [glm53-deploy](03-models/glm53-deploy/SKILL.md) | GLM-5.3 部署 |
| [step5-deploy](03-models/step5-deploy/SKILL.md) | Step5 部署 |
| [deepseek-v41-deploy](03-models/deepseek-v41-deploy/SKILL.md) | DeepSeek V4.1 1P1D 部署与巡检（Docker / Kubernetes） |
| [qwen36-deploy](03-models/qwen36-deploy/SKILL.md) | Qwen3.6-35B-A3B FP8 部署 |
| [kimi26-deploy](03-models/kimi26-deploy/SKILL.md) | Kimi K2.6 W4A16 部署 |
| [sglang-pd-health](04-ops/sglang-pd-health/SKILL.md) | SGLang PD 巡检与排障 |
| [aiclusterbench](05-tests/aiclusterbench/SKILL.md) | AIClusterBench 评测 |
| [aisbench](05-tests/aisbench/SKILL.md) | AISBench 造数与结果打包 |
| [evalscope-accuracy](05-tests/evalscope-accuracy/SKILL.md) | EvalScope 精度评测 |
| [vllm-bench](05-tests/vllm-bench/SKILL.md) | vLLM Bench 性能与稳定性 |
| [inference-report](06-reports/inference-report/SKILL.md) | 推理测试报告 |
