---
name: step5-deploy
description: Step5 部署。适用于混部部署。
---

## 随包脚本

先替换双下划线账号占位符，核对现场地址、权限和设备占用。未经授权不启停服务。

进入 scripts，核对 config.env 的节点、设备和容器，先 bash start.sh check，再 DRY=1 bash start.sh up。确认范围后 bash start.sh up，用 bash start.sh status 检查。

## 历史说明


# Step5 部署

核对四节点十六卡布局、并行参数与前缀缓存开关。性能档的固定接受率不可用于精度验收。先检查环境，再按授权启动和验收。

## 操作与判定

四节点混部样例采用 TP4、DP4、EP16。核对布局与当前引擎支持的组合，按节点列出 rank、可见卡及通信地址。把前缀缓存状态写入运行记录。使用已确认的 vLLM 启动模板，先检查模型标识和服务就绪情况，再交给测试任务。记录启动失败的首个 rank 和错误时间。
