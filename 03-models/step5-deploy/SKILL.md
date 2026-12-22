---
name: step5-deploy
description: 使用 vLLM 部署 Step5 FP8 W8A8 四节点混部实例，切换性能、精度和前缀缓存模式并核验服务。
---

# Step5 四节点混部

## 四节点混部启动 Step5 或切换测试模式

- **执行前**　先对照四个节点的环境、rank 和主地址，确认 TP4、DP4、EP16 及当前精度、性能或缓存设置。
- **异常处理**　部分节点等待集合通信时，先用 envdiff.sh 对照环境并查最早退出的 rank。避免在存活进程上重复派发。
- **验收与交付**　列出四节点到齐证据、服务入口和实际模式。切换模式后单独编号，保留切换前配置供回退。


选择四节点混部，先按任务区分精度和性能模式，核实现场镜像。

收到部署请求后，读取本目录的 manifest.yaml 和 `common/deployment.md`（源码仓库用 `../../common/deployment.md`），按下方方案自行完成检查、配置、启动与验收。仅在现场信息不足时集中询问。

**Step5-Channel-FP8-w8a8** · vLLM，IMAGE 默认空 · [版本与配置](references/compatibility.md)

以下数值来自随包脚本。先核对资源归属和已有服务，仅在获得授权后创建容器、启停进程或发送测试请求。

## 拓扑与运行模式

一个实例使用四台机器，每台四卡，TP4、DP4、EP16。Prefill 和 Decode 混部。用同一份配置启动所有 rank，避免各节点使用不同的权重、专家表或缓存策略。

| 目标 | 在 fp8/docker/scripts 目录执行的启动命令 | 结果解释 |
|---|---|---|
| 性能基线 | `MODE=perf PC=0 bash start.sh up` | 关闭前缀缓存，使用模拟接受率 |
| 重复前缀性能 | `MODE=perf PC=1 bash start.sh up` | 记录前缀长度、预热和命中率 |
| 精度评估 | `MODE=acc PC=0 bash start.sh up` | 标准拒绝采样，供精度工具调用 |

每次只选一行。性能模式的 MTP 使用 SYNTH_RATES，报告需注明模拟接受率。精度结果只从 acc 模式采集。

## 准备集群

1. 进入 fp8/docker/scripts，编辑 [config.env](fp8/docker/scripts/config.env)。按 rank 顺序核对 IPS、IP_PREFIX、IFACE 和 SSH_USER。不同节点容器名用 CONTAINERS 对齐。其他配置文件仅作参考，start.sh 读取 config.env。
2. 确认四台容器都能以相同路径访问脚本、MODEL_DIR、TOKENIZER_DIR 和 assets。核对 ep_table.json 与 expert_placement_decode.pt 的来源和适配版本。默认 API 端口 18118、RPC 端口 19292。
3. 运行 `bash bootstrap.sh probe` 检查连通性、设备、权重和磁盘。已有容器核对 vLLM 版本及挂载。新建时先填写 IMAGE，检查 MOUNTS 和 SHM_SIZE，再执行 `DRY=1 bash bootstrap.sh init`。确认后才运行 `bash bootstrap.sh init`。

## 预检和启动

在 fp8/docker/scripts 目录执行。预演仍会连接节点并进入容器，要求容器已运行。

~~~bash
bash start.sh check
DRY=1 MODE=perf PC=0 bash start.sh up
~~~

核对 [serve.sh](fp8/docker/scripts/serve.sh) 打印的四个 rank 与模式。选上表对应命令启动，再用 `bash start.sh status` 查看各节点状态。核对 LOG_ROOT 下的日志。默认 MAX_MODEL_LEN 为 140000，BATCH_TOKENS 为 32768，MAX_NUM_SEQS 为 64，三者分别约束上下文、批处理量和序列数量。

## 排障与切换

若有单个 rank 掉队，按 IPS 顺序查容器名、RPC 端口和网卡。加载专家表失败先核对容器内 ASSETS_DIR，尤其注意预演和正式启动时的工作目录。显存不足先降低并发再复测。切换模式前摘流并核对四个容器均归本实例使用，通过平台按已核实的作业 ID 停止。批量 stop 已禁用。

## 最小推理验收

在可访问服务的终端执行。示例使用本机地址，跨节点时替换为实际 API 地址。先核对模型列表，再将 MODEL 调整为接口返回的模型名。

~~~bash
BASE=http://127.0.0.1:18118
MODEL=step5
curl -fsS --max-time 10 "$BASE/v1/models"
curl -fsS --max-time 120 "$BASE/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"请用一句话介绍北京。\"}],\"max_tokens\":256}"
~~~

检查返回的 choices、正文和 finish_reason。若因长度截断且正文为空，增加输出预算后复查。记录镜像版本、权重路径、启动参数、返回状态和日志位置。
## 随包权重检查

独立包解压后在技能目录执行 `python common/check_weights.py /path/to/model.safetensors.index.json`。源码版从仓库根目录执行同一命令。仅适用于提供分片索引的权重。
