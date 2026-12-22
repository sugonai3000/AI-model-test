---
name: cluster-access
description: 集群接入。适用于登录检查、SSH、WebShell、入口速查、历史案例。
---

# 集群接入

## SSH 或 WebShell 登录后确认落点

- **执行前**　先在入口和最终容器分别运行 hostname、id 和 pwd。需要曙光浏览器命令通道时选 sugon-eshell-tunnel。
- **异常处理**　入口可达但目标不符时，按跳板、宿主机、容器逐层核对。主机指纹变化先向管理员核实，保留原记录。
- **验收与交付**　返回脱敏的节点别名、身份、容器与工作目录。文件交接另附两端一致的 SHA-256。


先核对目标、授权账号和登录落点。直连或跳板用 SSH，仅有控制台时用 WebShell。旧集群已下架，历史地址不可作为默认值。

## 操作与判定

在授权入口运行 hostname -f 和 id -un，逐项比对节点与账号。跳板连接沿用本地 SSH 别名和已核验的主机指纹。仅允许交互终端时改用获准的控制台。返回节点别名、接入方式和失败阶段，隐藏认证信息。

## 登录落点核验

从分配记录取得预期 hostname 和账号，不能用刚查询到的结果反填预期值。

- 直连或跳板机使用已有 SSH 配置。运行 `python3 identity.py EXPECTED_HOST EXPECTED_USER --ssh ALIAS`。项目专用配置追加 `--config /path/to/config`。跳板别名和最终节点分别校验。
- 仅支持交互会话时，在已登录的 WebShell 内运行 `python3 identity.py EXPECTED_HOST EXPECTED_USER`。未传脚本时手动执行 `hostname` 和 `id -un`，再用 `test -r /path/to/job/config.env` 确认任务文件可读。
- 返回 0 表示匹配，1 表示落点不符，2 表示未能采集。遇到主机指纹变化先向管理员核实，认证失败检查别名和账号。只报告失败阶段，不复制密钥和登录内容。

## 跳板与文件交接

复制 [别名模板](ssh.example) 到个人目录，替换两端地址和账号。直连去掉 ProxyJump。通过管理员提供的指纹核验两端主机，使用现有 SSH agent。先用 identity.py 验证 assigned-worker，然后向专用的新任务目录传输。

~~~bash
ssh -F ./ssh.example assigned-worker 'hostname && id -un'
sha256sum package.zip
scp -F ./ssh.example package.zip assigned-worker:job/package.zip
ssh -F ./ssh.example assigned-worker 'sha256sum job/package.zip'
scp -F ./ssh.example assigned-worker:job/summary.csv ./summary-new.csv
~~~

先确认目标文件不存在。两端摘要一致才解压。只回传脱敏结果。仅支持交互终端的集群改用平台文件管理器，核对同一挂载路径和摘要。
