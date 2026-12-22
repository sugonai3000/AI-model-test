---
name: vllm-bench
description: 使用 vllm bench serve 对已有服务做单次随机数据性能测试，记录原始日志。
---

# vLLM Bench 单次性能测试

## 对已有服务做一次随机负载测试

- **执行前**　区分本地 tokenizer 路径和服务暴露的模型名。记录输入、输出、种子和请求总数。仅指定 num-prompts 时并发上限记为未指定。
- **异常处理**　日志生成后先核对成功请求数。出现 404 查服务路径和模型名，出现上下文错误先检查长度预算。失败轮保留原日志。
- **验收与交付**　记录请求总数、成功数、输出吞吐及 TTFT、TPOT 的分位和单位。缺少目标分位时留空，禁止用均值代填。


先用 `vllm bench serve --help` 核对参数。确认目标、测试授权、上下文长度和模型代码可信度。脚本启用 --trust-remote-code。BASE_URL 只填服务根地址，MODEL 是测试机可读的模型目录，SERVED_MODEL_NAME 是对外服务名。

在 Skill 根目录运行 [基础脚本](scripts/run_vllm_bench.sh)。按现场替换示例值。

~~~bash
BASE_URL=http://localhost:8003 MODEL=/models/ SERVED_MODEL_NAME=qwen3-235b-9-20000 prompt_tokens=1024 completion_tokens=1024 batch=1 bash scripts/run_vllm_bench.sh
~~~

batch 对应总请求数，未单独限制并发。默认生成带时间戳的日志，可用 log_path 指定新文件。核对退出码、成功请求数、吞吐和时延，附日志路径。一次只运行一组参数，不清缓存。

[官方资料](https://docs.vllm.ai/en/stable/cli/bench/serve/)
