---
name: aiclusterbench
description: AIClusterBench 评测。适用于Agent精度、性能与SLO。
---

# AIClusterBench 评测

## 选择 ACB 测试路径和复核 SLO

- **执行前**　定长探测和独立种子复测按下文执行。离线精度选 acb-accuracy-suite，DeepSWE 补跑选 deepswe-acb-onepass，在线性能专项选 acb-infer-perf-test。
- **异常处理**　退出码为零仍需检查任务 status 和结果完整性。环境失败、请求失败和未达 SLO 分开记录。
- **验收与交付**　附最后通过点、首个失败点、独立复测种子和原始结果位置。未复测时只报候选点。


SWE-bench Verified 单独运行。定长压测，分开记录阶梯探测和独立 seed 复测结果。

## 操作与判定

性能测试按 1、2、4 等并发递增，首次违反目标时在最后通过点与失败点之间细化，再使用独立种子复测。检查输出 token 总数除以有效耗时是否与输出吞吐一致。Agent 评测单列任务编号、运行环境、补丁应用及测试结果，环境失败与未解决分开统计。

## [随包入口](scripts/cases.yaml)

从 scripts 目录执行。服务、测试数据和工具依赖由现场提供。

准备 PyYAML、现场 acb 和 InferenceX。复制 scripts 到独立工作目录，编辑 cases.yaml 的 target、输出路径、并发和阈值。生成配置会写入本地文件，不在配置中保存真实密钥。

~~~bash
python3 gen_config.py --cases cases.yaml --out configs_gen --list
bash run_perf.sh --dry-run
~~~

按 precheck.py --help 检查现场配置。授权后用 `bash run_perf.sh --case TC-6.2-01` 先跑一例。检查 logs 和输出目录。用 summarize.py 汇总，audit_perf.py 审计，gen_retest.py 与 run_retest.sh 做独立复测。本包未附 Agent 精度执行环境。
