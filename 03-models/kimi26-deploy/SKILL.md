---
name: kimi26-deploy
description: 在八卡 DCU 主机上创建 Docker 容器并启动 Kimi K2.6 W4A16，检查长上下文、前缀缓存和首次编译。
---

# Kimi K2.6 W4A16 单机八卡

## 单机八卡启动 Kimi K2.6 W4A16

- **执行前**　在容器内确认八张可见卡及顺序、TP8、权重挂载和模型名。存在同名容器时先核对归属与配置。
- **异常处理**　长输入失败时先核算模板、输入和输出预算。短请求也失败时先看最早的加载错误和卡占用。
- **验收与交付**　分别记录服务就绪、短请求和目标长输入的结果。只做过短请求时，长上下文能力标为待测。


选择单机八卡 TP8，首轮编译时跟踪日志，避免重复启动。

收到部署请求后，读取本目录的 manifest.yaml 和 `common/deployment.md`（源码仓库用 `../../common/deployment.md`），按下方方案自行完成检查、配置、启动与验收。仅在现场信息不足时集中询问。

**Kimi-K2.6-w4a16** · SGLang 0.5.10rc0 / DTK 26.04 · [版本与配置](references/compatibility.md)

以下数值来自随包脚本。先核对资源归属和已有服务，仅在获得授权后创建容器、启停进程或发送测试请求。

## 核对资源和参数

历史方案使用 SGLang 0.5.10rc0、TP8、PP1。W4A16 描述权重量化，计算类型为 bfloat16，KV 缓存使用 fp8_e4m3。换镜像先确认支持 dcu_mla 和脚本内的编译选项。

| 参数 | 随包值 | 迁移时检查 |
|---|---|---|
| NUMA | 0 0 0 0 1 1 1 1 | 按八张卡的实际亲和关系调整 |
| context-length | 262144 | 输入与输出合计不得超过上限 |
| max-running-requests | 256 | 调度上限，需逐档验证实际容量 |
| chunked-prefill-size | 16384 | 改动后比较首 token 延迟和吞吐 |
| mem-fraction-static | 0.9 | 给编译和运行时留出显存 |

## 准备 Docker

1. 检查八张卡的占用和设备映射。打开 [容器创建脚本](w4a16/docker/scripts/create_container.sh)，替换宿主机账号、容器用户、镜像命名空间和 /path/your_code_data/ 示例路径。确认 200g 共享内存配置、host 网络与特权模式符合环境要求。
2. 将包含 start.sh 的宿主机目录挂到 /work/kimi2.6，确认容器内能访问 /data 下的权重。检查同名 kimi26 容器和 30000 端口，已有服务优先核验，避免重复创建。
3. 在宿主机的 w4a16/docker/scripts 目录执行 `bash create_container.sh`，脚本会进入交互式容器。复用已有容器时直接进入其工作目录。

## 启动与验证

在容器内核对 [start.sh](w4a16/docker/scripts/start.sh) 的模型路径和分布式初始化端口 5001。脚本允许加载模型代码并监听所有接口，先确认权重来源和访问范围。

~~~bash
cd /work/kimi2.6
bash start.sh
~~~

服务前台运行，保留当前终端，在另一终端检查 kimi-k2.6-w4a16-256k.log。首次 Torch 编译单独计时。脚本默认带 --disable-radix-cache，测试前缀复用时在工作副本移除该参数，重启后核实生效。

## 结果判读与回退

短请求通过后，先固定并发增加输入长度，再固定输入增加并发。记录首 token 延迟、逐 token 延迟、吞吐和峰值显存。避免直接将 256K 与 256 并发同时作为验收条件。遇到编译报错先核对镜像与后端，遇到显存不足先降低并发。回退时保留日志，仅中断本次启动的前台进程。

## 最小推理验收

在可访问服务的终端执行。示例使用本机地址，跨节点时替换为实际 API 地址。先核对模型列表，再将 MODEL 调整为接口返回的模型名。

~~~bash
BASE=http://127.0.0.1:30000
MODEL=kimi2.6
curl -fsS --max-time 10 "$BASE/v1/models"
curl -fsS --max-time 120 "$BASE/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"请用一句话介绍北京。\"}],\"max_tokens\":256}"
~~~

检查返回的 choices、正文和 finish_reason。若因长度截断且正文为空，增加输出预算后复查。记录镜像版本、权重路径、启动参数、返回状态和日志位置。
## 随包权重检查

独立包解压后在技能目录执行 `python common/check_weights.py /path/to/model.safetensors.index.json`。源码版从仓库根目录执行同一命令。仅适用于提供分片索引的权重。
