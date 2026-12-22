---
name: evalscope-accuracy
description: 使用 evalscope perf 做单次推理性能测试，或用 evalscope eval 做精度评测和成绩复核。
---

# EvalScope 推理性能与精度评测

## 选择 EvalScope 精度回归或单点性能测试

- **执行前**　精度先固定数据划分、评分器、答案提取规则与样本数。性能先固定并发、请求数、输入输出和模板。
- **异常处理**　精度下降先抽查错误题的原始输出、截断与答案解析。超时和答错分别计数，补跑按题号去重。
- **验收与交付**　精度报正确数、总题数与缺失数。性能报实际成功请求数和延迟单位。不同评分器的分数单列。


## 单次性能测试

先用 `evalscope perf --help` 核对版本参数，确认授权、完整聊天接口、分词器与上下文容量。默认输入 32000、输出 1024，需要至少 33024 token 并为模板留余量。示例分词器需核实与服务匹配，可用 TOKENIZER_PATH 指向本地目录。

在 Skill 根目录执行 [perf.sh](scripts/perf.sh)。

~~~bash
MODEL=DeepSeek-V4-Pro API_URL=http://127.0.0.1:8000/v1/chat/completions PARALLEL=16 NUMBER=64 bash scripts/perf.sh
~~~

PARALLEL 是并发，NUMBER 是总请求数。用 prompt_tokens、completion_tokens 调整长度。默认生成带时间戳的日志，log_path 可指定新文件。核对失败数、吞吐和时延。

## 精度评测

执行前核对版本、样本、提示模板和评分器。按数据集逐轮汇总有效样本和失败项。对照原始日志复核成绩表，保留分学科证据。

## 操作与判定

核对 evalscope eval --help 后按当前版本生成参数。固定数据集修订、样本 ID、聊天模板、思考预算和答案提取方式。先抽样复核原始答案和判分，再执行全量。每轮列出计划数、完成数、正确数和无效数。MATH-500 多轮重复不得当作不同题目数。

## [随包入口](scripts/run.py)

从 scripts 目录执行。服务、测试数据和工具依赖由现场提供。

安装现场适配的 EvalScope，确认数据集注册名、目录和服务名。以下命令仅生成两题预演计划。

~~~bash
export MODEL=MODEL_NAME API_URL=http://127.0.0.1:8000/v1 DATASET=math_500
export DATA_PATH=/path/to/math500 MAX_TOKENS=4096 BATCH=1
python3 run.py plan
~~~

按本地适配器确认 DATA_KEY（默认 dataset_id）。获准后将 plan 改为 smoke，核对两题均有有效评分，再按要求执行 full。每轮生成独立目录，检查 exit.txt、run.log 和样本数。仅 MMLU-Pro 六列成绩表用 `python3 check.py 日志路径 总题数` 复核 14 个学科。

[官方资料](https://evalscope.readthedocs.io/zh-cn/latest/)
