---
name: dataset-synthesis
description: 用本地分词器生成随机定长、混合长度、共享前缀 JSONL，或准备 AISBench 原生 tokenid 造数命令。
---

# 性能数据集合成

在解压目录运行。先确认本地 tokenizer、上下文上限、输出预算、样本数和缓存场景。先小批验证再放大。随机英文词表用于性能负载，不能用于精度评分。Python 3.10+。

~~~bash
python -m pip install -r requirements.txt
python scripts/generate.py --tokenizer /models/local --tokens 1024 --count 4 --target 1024 --context 8192 --output ./random
python scripts/generate.py --tokenizer /models/local --tokens 1024 4096 --count 8 --context 8192 --format gsm8k --output ./mixed
python scripts/generate.py --tokenizer /models/local --tokens 65536 --prefix 0.9 --count 4 --context 131072 --target 1024 --seed 42 --output ./pc90
~~~

输出 samples.jsonl 和 dataset_info.json。默认 prompt 字段，gsm8k 输出 question 和占位 answer，需匹配实际读取器。长度按顺序轮换，公共前缀按最短长度乘比例向下取整。至少两条才测全组公共前缀。逐条解码重编码、去重并检查上下文。后缀过短或分词不稳定会失败。--chat 额外核算本地聊天模板后的长度，文件仍保存原文。--target 仅预留生成空间。服务端模板、实际输出和缓存命中率需另测。

[七档预设](presets.json) 采用 1K=1024。256K 输入加 1024 输出至少需要 263168 上下文，模板开销另计。

## AISBench 原生造数

~~~bash
python scripts/generate.py --ais-model vllm_api_stream_chat --tokens 8192 --count 64 --prefix 0.9 --target 1024 --context 32768
~~~

AISBench 官方文档指出 tokenid 模式会 decode 后再发送，请求长度可能偏离设定值，且此随机模式仅用于性能测评，不能测精度。示例仅打印命令，无需 transformers，不生成文件或发起压测。原命令行不含种子参数，若必须固定随机样本，请按官方文档改用自定义配置模板。先对照 [官方合成数据说明](https://ais-bench-benchmark.readthedocs.io/zh-cn/latest/advanced_tutorials/synthetic_dataset.html) 和本机 ais_bench --help 核对 synthetic_gen_tokenid、模型配置及服务端 token ID 支持。原生模式不保证与离线随机种子一致。需要真实语料时选用仓库 05-tests 中的 AISBench GSM8K 脚本。
