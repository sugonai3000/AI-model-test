---
name: glm53-deploy
description: GLM-5.3 部署。适用于FP8、W4A8参数、W4A8运维、PD工作区生成、补丁核验。
---

## 随包脚本

先替换双下划线账号占位符，核对现场地址、权限和设备占用。未经授权不启停服务。

FP8 在 fp8 下复制 assets/cluster.env.example 为 cluster.env、assets/nodes.example.tsv 为 nodes.tsv，填好后依次用 bash 运行 scripts/create_containers.sh、scripts/start_all.sh、scripts/verify_service.sh。pd/scripts 是独立编排方案。w4a8/assets 只提供角色脚本，不能复用 FP8 的配置。

## 历史说明


# GLM-5.3 部署

先确定精度、拓扑和运行环境。FP8 与 W4A8 分别匹配权重和镜像。Docker 和 K8s 启动包分开管理。仅指定补丁版本时核验 PR71。

## 操作与判定

登记镜像摘要、量化配置、权重索引和通信设备。3P1D 示例用三组双节点 Prefill 和一组四节点 Decode，每节点四卡。按组核对 rank 唯一性及总卡数。生成启动计划，列出各组地址、端口、并行参数和 Router 注册表。使用目标环境已审核的启动器，启动后比对三个 P 和一个 D 的实际注册状态。失败时保留本次日志，仅回滚本次资源。
