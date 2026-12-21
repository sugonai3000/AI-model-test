# 数据集准备

[魔搭下载](dataset-download/SKILL.md) · [随机合成与 AISBench](dataset-synthesis/SKILL.md)

下载适用于有标准答案的评测或真实语料。合成适用于控制输入长度与前缀比例的压测。只需工具自带 random 时可直接使用测试 Skill。

## 数据集登记

每个数据集建一份版本记录，填写来源、许可、版本、校验和、样本数、划分和预处理命令。受限数据只保留获取说明。
精度任务记录答案提取规则与评分器。性能任务记录实际分词器、长度分布、重复前缀比例和随机种子。同名数据集的不同抽样不可直接合并比较。

## 数据准备与验收

复制 [登记表](registry.csv) 为现场记录。示例仅用于测试工具。自行从有权使用的数据源取得样本，按版本填写许可、划分和摘要，保留原文件。每个 JSONL 文件独立登记。

| 用途 | 数据与字段 | 核验 |
|---|---|---|
| 数学精度 | MATH-500 的 problem、answer | 全量预期 500 题，保留答案抽取方式 |
| 选择题 | MMLU-Pro 的 question、options、answer、category | 按学科分别计数，复核总数 |
| 数学语料 | GSM8K 的 question、answer | 分开记录原始题与性能造数 |
| 年度数学题 | AIME 的题面、答案和年份 | 分年份登记，字段按实际版本指定 |
| 随机负载 | [vLLM](../05-tests/vllm-bench/SKILL.md) 或 [EvalScope](../05-tests/evalscope-accuracy/SKILL.md) | 固定种子、输入输出长度和请求数 |
| 定长、共享前缀和长上下文 | [AISBench 造数](../05-tests/aisbench/scripts/gen_gsm8k.py) | 留出模板与输出预算，单独核实实际命中率 |

~~~bash
python inspect_jsonl.py example.jsonl --fields question answer --expected 2
python inspect_jsonl.py math.jsonl --fields problem answer --expected 500
python inspect_jsonl.py perf.jsonl --fields prompt --text prompt --tokenizer /models/local --length 1024
~~~

复测时增加 --sha256 加首次登记值。摘要按原始字节计算，换行变化也会影响结果。重复行只计数，精度数据需调查重复来源。可选分词检查依赖 transformers 和本地 tokenizer，按文本原样统计，未加聊天模板或特殊 token。shared_tokens 为所有样本公共前缀长度，多前缀组应拆分核验。
