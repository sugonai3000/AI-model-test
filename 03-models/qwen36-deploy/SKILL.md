---
name: qwen36-deploy
description: 用于 Qwen3.6-35B-A3B FP8 的可配置 TP 的 SGLang部署、启动参数核对和服务验收。仅适用于该权重规格。
---

## 随包脚本

先替换双下划线账号占位符，核对现场地址、权限和设备占用。未经授权不启停服务。

在已安装 SGLang 的容器中设置 MODEL_PATH、SERVED_MODEL_NAME、HIP_VISIBLE_DEVICES、TP_SIZE、PORT 和 DISABLE_RADIX_CACHE，执行 bash scripts/run_server.sh。该脚本绑定所有接口，先核对访问范围。下方仅为简化示例。

## 历史说明


# Qwen3.6-35B-A3B FP8

## 部署前

先用 inference-preflight 核对镜像、权重分片、可用设备、显存与端口。核对权重架构、FA3 和 EAGLE 支持。原脚本默认 TP=1，按分配卡数和显存设置 TP_SIZE。27B 需另核参数，禁止套用 Qwen3.8 脚本。

## 启动模板

历史配置尚未在当前环境复测。先在目标容器设定 MODEL_PATH、MODEL_NAME 和 PORT，检查启动器帮助与参数兼容性。仅在授权部署时执行。模板绑定本机，跨容器访问另核监听范围。若要求加载模型自定义代码，先审查来源和版本。

```bash
sglang serve --model-path "${MODEL_PATH:?}" --served-model-name "${MODEL_NAME:?}" --host 127.0.0.1 --port "${PORT:?}" \
  --dtype bfloat16 --pp-size 1 --page-size 64 --mem-fraction-static 0.9 --kv-cache-dtype fp8_e4m3 --chunked-prefill-size 16384 \
  --tp-size "${TP_SIZE:-1}" --attention-backend fa3 --mm-attention-backend fa3 --speculative-algorithm EAGLE --speculative-num-steps 3 --speculative-eagle-topk 1 --speculative-num-draft-tokens 4 --mamba-radix-cache-strategy extra_buffer --enable-metrics --enable-cache-report --tool-call-parser qwen3_coder --reasoning-parser qwen3
```

## 验收与回退

在同容器另开终端，设置相同 PORT，执行 `curl -fsS "http://127.0.0.1:$PORT/v1/models"` 核对模型名，再发短请求确认生成正常结束。默认保留前缀缓存。NoPC 测试追加 --disable-radix-cache，固定样本和并发。验证普通对话、推理字段和工具调用解析。若投机解码初始化失败，成组移除四项 speculative 参数复测并记录差异。

记录镜像摘要、卡数、实际参数、日志位置和验收结果。失败时保留首个错误，仅停止本次启动的进程并恢复之前的参数。
