---
name: evalscope-accuracy
description: EvalScope 精度评测。适用于评测及成绩复核、CLI与耗时探针。
---

# EvalScope 精度评测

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
