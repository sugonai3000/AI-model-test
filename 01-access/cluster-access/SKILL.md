---
name: cluster-access
description: 集群接入。适用于登录检查、SSH、WebShell、入口速查、历史案例。
---

# 集群接入

先核对目标、授权账号和登录落点。直连或跳板用 SSH，仅有控制台时用 WebShell。旧集群已下架，历史地址不可作为默认值。

## 操作与判定

在授权入口运行 hostname -f 和 id -un，逐项比对节点与账号。跳板连接沿用本地 SSH 别名和已核验的主机指纹。仅允许交互终端时改用获准的控制台。返回节点别名、接入方式和失败阶段，隐藏认证信息。

## 登录落点核验

从分配记录取得预期 hostname 和账号，不能用刚查询到的结果反填预期值。

- 直连或跳板机使用已有 SSH 配置。运行 `python3 identity.py EXPECTED_HOST EXPECTED_USER --ssh ALIAS`。项目专用配置追加 `--config /path/to/config`。跳板别名和最终节点分别校验。
- 仅支持交互会话时，在已登录的 WebShell 内运行 `python3 identity.py EXPECTED_HOST EXPECTED_USER`。未传脚本时手动执行 `hostname` 和 `id -un`，再用 `test -r /path/to/job/config.env` 确认任务文件可读。
- 返回 0 表示匹配，1 表示落点不符，2 表示未能采集。遇到主机指纹变化先向管理员核实，认证失败检查别名和账号。只报告失败阶段，不复制密钥和登录内容。
