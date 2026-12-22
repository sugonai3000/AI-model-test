---
name: aisbench
description: 使用 ais_bench 做单次定时压力测试、GSM8K 造数与结果审计。
---

# AISBench 性能测试与数据准备

## 准备 GSM8K 负载或执行单次定时压力测试

- **执行前**　确认现场配置可读，核对 tokenizer、字段、预热次数、压力时长和输出目录。只需原生随机造数命令时选 dataset-synthesis。
- **异常处理**　找不到 stable_stage 时检查实际持续时间、有效样本与汇总器配置。保留原目录，不能直接拿全程均值替代。
- **验收与交付**　返回预热和稳态区间、成功数与总数、延迟分位和结果目录。共享前缀比例与服务端实测命中率分列。


## [单次压力测试](scripts/perf.sh)

先核对现场 ais_bench --help 是否支持 pressure 和 stable_stage。使用现场可信的 cfg_main.py 和数据集（均未随包提供）。按配置检查实际输入长度、共享前缀与上下文预算。128K 档位由配置和数据决定。确认服务地址、压测授权和时间窗口后，在 Skill 根目录执行一次。

~~~bash
HOST_IP=127.0.0.1 HOST_PORT=19923 bash scripts/perf.sh /path/to/manual_m1_128k/cfg_main.py
~~~

替换示例地址和配置路径。默认使用 GLM-5.3 FP8，服务名 glm5.3-fp8，批大小 46，预热 20 次，压力时长 2130 秒，输出上限 1024，request-rate 为 0。可用 MODEL_PATH、MODEL_NAME、BATCH_SIZE、NUM_WARMUPS、PRESSURE_TIME、MAX_OUT_LEN、REQUEST_RATE 覆盖。免鉴权使用 EMPTY。默认结果写入当前目录下带时间戳的 pressure/out_c46_*，可通过 WORK_DIR 指定新目录。核对完成数、失败数和 stable_stage 汇总后报告结果路径。

## 数据准备

定长与共享前缀样本用于性能测试，校验实际分词长度。交付时核对运行编号、原始记录与逐请求证据。此入口不包含通用精度执行器。

## 操作与判定

先用目标 tokenizer 统计提示模板占用。用共享前缀加独立后缀构造定长输入，重新分词检查实际长度和公共前缀。只保存合成参数和统计值。逐请求核对运行编号、完成状态、输入输出 token 数，汇总缺失与重复请求。构造的共享比例与服务端实测命中率分别列示。

## [随包入口](scripts/gen_gsm8k.py)

从 scripts 目录执行。服务、测试数据和工具依赖由现场提供。

准备 transformers、可信本地 tokenizer 和 GSM8K JSONL。先执行 `python3 gen_gsm8k.py --help`，再小批造数。

~~~bash
python3 gen_gsm8k.py --tokenizer /path/to/model --corpus /path/to/gsm8k.jsonl --input-len 1024 --number 4 --pc-ratio 0.9 --out-dir ./dataset
~~~

用 check_prefix.py 核实际 token 长度与共享比例，probe_fixed_prefix.py 探测固定前缀，validate_delivery.py 核交付目录。各工具用 --help 查看参数。

[官方资料](https://github.com/AISBench/benchmark)
