---
name: sglang-pd-health
description: SGLang PD 巡检与排障。适用于进程日志、服务验收、故障定位。
---

# SGLang PD 巡检与排障

先核对进程、当次日志，再核对 Router、每个 Worker 和模型 ID。异常时按时间线定位首个失败节点。压测中不重启、不发额外推理请求。

## 操作与判定

在可信环境运行 python3 router.py "$ROUTER" "$MODEL_ID" "$PLAN"。PLAN 是本地 JSON 文件，以获准访问的 Worker URL 为键，prefill 或 decode 为值。脚本只读访问健康、注册及模型接口。退出码 1 代表检查不符，2 代表采集或参数异常。对照同一时间窗口的日志和通信计数器定位故障。
