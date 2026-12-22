---
name: sglang-pd-health
description: SGLang PD 巡检与排障。适用于进程日志、服务验收、故障定位。
---

# SGLang PD 巡检与排障

## 定位服务无响应、首 token 慢或解码中断

- **执行前**　先取同一时间窗内 Router、P、D 日志和两次设备采样，记录时区。巡检期间保持缓存与流量不变。
- **异常处理**　无后端先查注册。首 token 前超时查排队、预填充和传输。已出字后停顿查 D 日志。保留最早错误及前后文。
- **验收与交付**　给出受影响角色、首次异常时间、日志位置和下一条验证动作。只有时间相关性时把原因标为假设。


先核对进程、当次日志，再核对 Router、每个 Worker 和模型 ID。异常时按时间线定位首个失败节点。压测中不重启、不发额外推理请求。

## 操作与判定

在可信环境运行 python3 router.py "$ROUTER" "$MODEL_ID" "$PLAN"。PLAN 是本地 JSON 文件，以获准访问的 Worker URL 为键，prefill 或 decode 为值。脚本只读访问健康、注册及模型接口。退出码 1 代表检查不符，2 代表采集或参数异常。对照同一时间窗口的日志和通信计数器定位故障。

## 巡检与日志定位

从已批准的拓扑生成 plan.json，格式见 [1P1D 示例](plan.example.json)。3P1D 填三个 prefill 和一个 decode 实例的服务地址，不逐卡填 rank。不要从 Router 返回值生成预期清单。

~~~bash
python3 router.py "$ROUTER" "$MODEL_ID" plan.json
python3 first_error.py router.log prefill.log decode.log
~~~

| 现象 | 下一步 |
|---|---|
| 注册不一致 | 对照分配记录核实每个实例的地址和角色，检查是否有旧实例 |
| unhealthy worker | 按输出地址查看该实例本轮日志和重启次数 |
| 直连失败 | 对照最后一条 checking 核实节点和端口，从 Router 所在网络复查 |
| 模型名不符 | 核对 served-model-name 和 Router 指向的服务 |

日志工具只输出各文件首条匹配的行号和关键词。0 为未匹配，1 为有线索，2 为存在不可读文件。按时间戳复核上下文，区分首发故障和后续超时。健康检查通过仍需另行授权才做生成验证。

## 监控与退出诊断

在分配节点执行 `bash monitor.sh 6 > devices.log`，每 10 秒记录一次 DCU 状态。按卡比较温度、显存、利用率。对齐 UTC 时间与服务日志，采集失败标记未知。

~~~bash
ss -lnt "sport = :$PORT"
docker inspect --format '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}' "$CONTAINER"
docker logs --timestamps --tail 500 "$CONTAINER" > current.log 2>&1
kubectl --context "$CTX" -n "$NS" logs "$POD" -c "$CONTAINER" --previous --timestamps --tail=500 > previous.log
~~~

根据运行环境选用。Kubernetes 未重启时去掉 --previous。137 只说明可能收到 SIGKILL，结合 OOMKilled、容器状态与事件判断。日志保留在现场，交付前隐藏请求内容和凭据。
