---
name: qwen36-deploy
description: 在已有 SGLang 环境部署 Qwen3.6-35B-A3B FP8，配置可见卡、张量并行、EAGLE 和前缀缓存。其他规格需另行验证。
---

# Qwen3.6-35B-A3B FP8 部署

## 在已有 SGLang 环境启动 Qwen3.6-35B-A3B

- **执行前**　核对 FP8 权重、实际可见卡和 TP。启用 EAGLE 前单独确认草稿模型路径和兼容性。
- **异常处理**　遇到参数不识别时先对照当前环境的启动帮助。草稿模型加载失败时保留报错，经确认后用相同权重做关闭 EAGLE 的对照。
- **验收与交付**　记录服务名、卡号、TP、草稿模型与实际生效的推测解码配置。未做同条件对照时不报告加速比。


只匹配 35B-A3B FP8，使用已有 SGLang 环境，默认单卡。

收到部署请求后，读取本目录的 manifest.yaml 和 `common/deployment.md`（源码仓库用 `../../common/deployment.md`），按下方方案自行完成检查、配置、启动与验收。仅在现场信息不足时集中询问。

**Qwen3.6-35B-A3B-FP8** · SGLang，镜像待核 · [版本与配置](references/compatibility.md)

以下数值来自随包脚本。先核对资源归属和已有服务，仅在获得授权后创建容器、启停进程或发送测试请求。

## 适用范围

[run_server.sh](fp8/sglang/scripts/run_server.sh) 在现有容器或推理环境中直接启动 SGLang。确认权重为 35B-A3B FP8，检查分片索引、分词器、FA3 与 EAGLE 支持。27B 和 Qwen3.8 需要各自的参数依据。

| 环境变量 | 默认值或含义 | 调整原则 |
|---|---|---|
| MODEL_PATH | 容器内权重目录 | 从容器内部确认 config.json 和分片可读 |
| SERVED_MODEL_NAME | API 对外名称 | 客户端与评测配置使用相同名称 |
| HIP_VISIBLE_DEVICES | 0 | 仅填已分配的设备编号 |
| TP_SIZE | 1 | 多卡时同步调整可见设备和 TP，确认模型可切分 |
| DISABLE_RADIX_CACHE | 0 | 0 保留缓存，1 关闭 |
| PORT | 30000 | 避开同机其他实例 |

## 启动

在 fp8/sglang/scripts 目录执行下列单卡示例。先按实际挂载修改 MODEL_PATH，核对显存余量。脚本使用 --trust-remote-code 和 0.0.0.0，先确认模型代码来源与网络访问范围。

~~~bash
export MODEL_PATH=/public/ai_data/model/Qwen3.6-35B-A3B-FP8
export SERVED_MODEL_NAME=qwen36-35b-a3b
export HIP_VISIBLE_DEVICES=0 TP_SIZE=1 PORT=30000
export DISABLE_RADIX_CACHE=0
bash run_server.sh
~~~

脚本在前台运行。双卡示例需同时改为 HIP_VISIBLE_DEVICES=0,1 和 TP_SIZE=2。对比 NoPC 时在另一轮启动前设 DISABLE_RADIX_CACHE=1，保持输入样本、请求顺序、并发和输出长度一致。

## 优化和排障

- 脚本使用 bfloat16 计算、fp8_e4m3 KV 缓存、page size 64、分块预填充 16384。权重加载失败先查挂载和量化支持。
- EAGLE 配置为 3 步、top-k 1、4 个草稿 token。初始化失败先核对框架版本，在工作副本成组移除四个 speculative 参数做对照，并记录配置差异。
- 缓存策略为 extra_buffer。对比前缀复用时核对启动日志与缓存报告。工具调用使用 qwen3_coder，推理解析使用 qwen3。普通生成通过后另测工具参数能否解析为 JSON、推理内容能否与正文分离。
- 若显存不足，记录可见设备、TP 和静态显存占比，逐项调整。退回基线时仅停止本次前台进程，并恢复原环境变量。

## 最小推理验收

在可访问服务的终端执行。示例使用本机地址，跨节点时替换为实际 API 地址。先核对模型列表，再将 MODEL 调整为接口返回的模型名。

~~~bash
BASE=http://127.0.0.1:30000
MODEL=qwen36-35b-a3b
curl -fsS --max-time 10 "$BASE/v1/models"
curl -fsS --max-time 120 "$BASE/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"请用一句话介绍北京。\"}],\"max_tokens\":256}"
~~~

检查返回的 choices、正文和 finish_reason。若因长度截断且正文为空，增加输出预算后复查。记录镜像版本、权重路径、启动参数、返回状态和日志位置。
## 随包权重检查

独立包解压后在技能目录执行 `python common/check_weights.py /path/to/model.safetensors.index.json`。源码版从仓库根目录执行同一命令。仅适用于提供分片索引的权重。
