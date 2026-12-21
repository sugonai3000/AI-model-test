# GLM-5.3 版本对照

| 权重 | 镜像或框架 | 部署方式 | 依据 |
|---|---|---|---|
| GLM-5.3-Channel-FP8-w8a8-1015 | SGLang 0.5.18 · glm5.3_v1111 | Docker FP8 PD | [脚本配置](../fp8/docker/assets/cluster.env.example) |

P TP8 / D TP16。W4A8 3P1D 另用 w4a8/launch，MODEL_PATH 外部提供，镜像待核。Kubernetes 2P1D 用 fp8/k8s/scripts，单独核对容器镜像。

变更时追加镜像摘要、优化参数、回退版本和验证记录。
