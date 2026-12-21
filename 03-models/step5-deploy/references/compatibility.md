# Step5 版本对照

| 权重 | 镜像或框架 | 部署方式 | 依据 |
|---|---|---|---|
| Step5-Channel-FP8-w8a8 | vLLM，IMAGE 默认空 | 四节点混部 | [脚本配置](../fp8/docker/scripts/config.env) |

config.pod5.env 有 step5:sglang112 示例。使用前确认镜像内存在 vLLM，精度测试选 acc。

变更时追加镜像摘要、优化参数、回退版本和验证记录。
