---
name: vllm-bench
description: vLLM Bench 性能与稳定性。适用于压测与波动诊断。
---

# vLLM Bench 性能与稳定性

先固定输入输出、采样、缓存和并发。区分预热、探测、正式与稳态。客户指定底层脚本保持不变。未核实连续时长和异常日志时只报告候选并发。

## 操作与判定

先以 vllm bench serve --help 核对版本参数。明确并发上限、请求数和时延阈值。逐档记录 TTFT P90、TPOT P90 和成功率，字段不齐标为无法判定。首次超限后在通过点和失败点之间细化。候选点独立复测三轮，逐轮判定。无失败上界时报告已测上限。清缓存须另行确认目标和业务影响。

## [随包入口](scripts/xb_run.sh)

从 scripts 目录执行。服务、测试数据和工具依赖由现场提供。

准备 Bash、Python 3、curl 和 vLLM CLI。先执行 `bash xb_run.sh 64K 8 --dry-run`。实际运行前设置 BASE_URL（不带 /v1）、MODEL（本地权重目录）、SERVED_MODEL_NAME、独立 OUT_ROOT，并核对七档输入长度、前缀比例和时延门限。

获准后去掉 --dry-run 跑一个点，--refine 细化，--formal 跑三轮，--steady 做稳态。用 `bash xb_run.sh --report` 汇总。xb_auto.sh 负责连续调度，xb_watch.sh 查看进度。独立分块验证可用 `bash xb_stability_vllm.sh 64K 8 30`。清缓存默认关闭，要求清缓存的方案必须先获授权并确认独占目标，设置 RESET_ENABLE=1，逐轮核实清理成功，否则不得报告正式成绩。
