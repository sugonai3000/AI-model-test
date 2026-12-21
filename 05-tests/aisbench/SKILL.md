---
name: aisbench
description: AISBench 造数与结果打包。适用于GSM8K造数、结果审计与打包。
---

# AISBench 造数与结果打包

定长与共享前缀样本用于性能测试，校验实际分词长度。交付时核对运行编号、原始记录与逐请求证据。此入口不包含通用精度执行器。

## 操作与判定

先用目标 tokenizer 统计提示模板占用。用共享前缀加独立后缀构造定长输入，重新分词检查实际长度和公共前缀。只保存合成参数和统计值。逐请求核对运行编号、完成状态、输入输出 token 数，汇总缺失与重复请求。构造的共享比例与服务端实测命中率分别列示。

## [随包入口](scripts/gen_gsm8k.py)

从 scripts 目录执行。服务、测试数据和工具依赖由现场提供。

准备 transformers、可信本地 tokenizer 和 GSM8K JSONL。先执行 `python3 gen_gsm8k.py --help`，再小批造数。

~~~bash
python3 gen_gsm8k.py --tokenizer /path/to/model --corpus /path/to/gsm8k.jsonl --input-len 1024 --number 4 --pc-ratio 0.9 --out-dir ./dataset
~~~

用 check_prefix.py 核实际 token 长度与共享比例，probe_fixed_prefix.py 探测固定前缀，validate_delivery.py 核交付目录。各工具用 --help 查看参数。此包负责数据准备和审计，推理需现场 AISBench。
