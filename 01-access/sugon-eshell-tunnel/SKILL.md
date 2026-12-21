---
name: sugon-eshell-tunnel
description: 在曙光 AI Console（E-Shell）上建立可复用的命令通道，默认连到 bastion 跳板机，可用 --target 跳进指定 pod / docker 容器 / 其它设备执行命令，把"点网页 + 截图 OCR"换成"发命令 + 收纯文本"。用于批量抓 kubectl、docker、日志、IP、端口、md5 等精确输出。登录态过期时会向用户索取用户名和密码。内置出网闸：装包、下载模型、拉镜像、git 远端、设代理等出网动作整批拒绝。
agent_created: true
---

# 曙光 E-Shell 命令通道

网页终端的本质是 WebSocket 上的 PTY。截图 + OCR 会把 `0/O`、`l/1`、端口、md5 读错，长输出还会折行截断。本 skill 直接接管那条 WebSocket：**登录一次 → 写命令清单 → 一次跑完 → 读纯文本**。

```bash
SKILL="<本 skill 目录>"        # 换成绝对路径，例：C:/Users/<你>/.workbuddy/skills/sugon-eshell-tunnel
```

## 默认环境已预置，别先问地址

`scripts/defaults.json` 里写好了控制台与跳板机，登录态存在 `~/.sugon-eshell/state.json`（约 3～4 天有效）。所以**第一步永远是直接跑**，不要一上来就问控制台地址：

| 项 | 默认值 |
|---|---|
| 控制台 | `http://1.2.3.4:6080` |
| 跳板机（落点） | `1.2.3.4` = `bastion`，用户 `USER`，家目录 `/public/home/USER` |

## 第 0 步：先连上

```bash
cd <工作目录>
node "$SKILL/scripts/connect.js"
```

三种结果：

| 输出 | 含义 | 下一步 |
|---|---|---|
| `✅ 通道就绪` + 环境概览 | 登录态还有效 | 进第 1 步 |
| `NEED_CREDENTIALS` | 登录态过期，要凭据 | **这时才问用户**用户名和密码（见下） |
| `NO_CHANNEL` | 地址不对 / 账号没终端权限 | 让用户确认控制台地址与账号权限 |

它顺手落一份 `env.txt`：主机名、用户、IP、`docker ps` 容器清单、`kubectl get pods` —— **把这份清单给用户看，问他"要进哪个容器或设备"**。

### 要凭据时怎么问

> 登录态过期了，给我一下平台账号：用户名 + 密码。密码我只写进临时文件、用完立刻删。

```bash
# 用文件写入工具把密码写成单行 .sugon-pass（别用 printf 拼，密码带引号会炸）
node "$SKILL/scripts/connect.js" --user <用户名> --pass-file .sugon-pass
```

密码文件读完即删；`SUGON_PASS` 也行，但不如文件干净。

## 第 1 步：跳到客户指定的容器 / 设备

`--target` 支持四种简写（也可以直接 `--enter '任意进入命令'`）：

| 写法 | 实际执行 | 适用 |
|---|---|---|
| `pod:<名称>` | `kubectl exec -it <名称> -- bash` | 同 namespace 的 pod |
| `pod:<ns>/<名称>` | `kubectl -n <ns> exec -it <名称> -- bash` | 指定 namespace |
| `docker:<容器名>` | `docker exec -it <容器名> bash` | 有 daemon 权限的节点（bastion 上 USER 没有，见 `references/local-env.md`） |
| `ssh:<主机>` | `ssh <主机>` | 其它节点/设备，如 `ssh:p5c4` |

```bash
node "$SKILL/scripts/connect.js" --target ssh:p5c4        # 经 bastion 跳到 p5c4
node "$SKILL/scripts/connect.js" --target pod:glm53-xxx-kqh7b
```

它会进入目标、跑 `hostname; whoami; pwd` 验证，结果写 `target.txt`，并把跳转方式记进 `target.json`。

## 第 2 步：写 cmds.json（**不写前缀**）

```json
[
  "hostname -I",
  "kubectl get pods -o wide | head -20",
  "ls /public/home/USER | head"
]
```

## 第 3 步：执行

```bash
cd <该任务的独立目录>      # grab.js 往 cwd 写 cmdN.txt，一个任务一个目录
node "$SKILL/scripts/grab.js"
```

目录里有 `target.json` 时，grab 会**自动给每条命令套上跳转前缀**（送进 pod / 容器 / 另一台机器执行），控制台会打印用了哪个前缀。不想套就加 `--raw`。

产物：`cmd1.txt`…`cmdN.txt` + `all.txt`。

## 第 4 步：读结果

先看字符数是否合理，再 `grep` 定位关键行。**不要凭记忆复述输出，回文件核对。**

## 换目标 / 同时跑多台

每次执行 `connect.js --target X` 都会覆盖当前目录的 `target.json`。要并行跑多个目标，就**每个目标一个独立工作目录**，各自 `connect` 一次。

`--raw` 场景下自己写前缀也行（多行脚本别塞 heredoc，用 base64）：

```json
["docker exec op_test_p5c4 bash -lc 'nvidia-smi'"]
```

## 环境变量

| 变量 | 作用 |
|---|---|
| `SUGON_CONSOLE` | 覆盖控制台地址（默认取 `defaults.json` / `.sugon-conn.json`） |
| `SUGON_STATE` | 登录态路径，默认 `~/.sugon-eshell/state.json`（cwd 有 `state.json` 时优先用它） |
| `SUGON_CMDS` | 命令清单路径，默认 `cmds.json` |
| `SUGON_CMD_TIMEOUT` | 单条轮询上限（×400ms），默认 900 ≈ 6 分钟 |
| `SUGON_BROWSER` | Chrome/Edge 可执行文件路径 |
| `SUGON_NODE_PATH` | 指向已装好 `playwright-core` 的 `node_modules` |
| `SUGON_RAW` / `--raw` | 关闭自动跳转前缀 |
| `SUGON_USER` / `SUGON_PASS` | 用户名 / 密码 |

单条快查（不开浏览器，需 `npm i ws`）：`node "$SKILL/scripts/sh.js" '<命令>' <主机IP>`

## 出网闸（默认拦截，无开关）

`netguard.js` 在发命令**之前**静态扫描，命中即整批取消（`exit 3`），连浏览器都不启动。拦的是：pip/conda/npm/apt 装包、`docker pull`、`hf/modelscope download`、`git clone/push`、设代理、`nc/socat/telnet`、`curl | sh`、任何指向非内网地址的请求。

- 白名单：`127.x`、`10.x`、`172.16-31.x`、`192.168.x`、`173.30.x`（集群 pod 段）、无点主机名、`*.local/.lan/.svc/.cluster.local`
- **`$变量`拼的地址按外网处理** → 要访问内网就写死 IP / 主机名
- 被拦了：**停下来告诉用户**"这条需要联网，请你人工执行或给一条合规通道"，不要找变通（base64 藏、借别的进程发都会被扫出来）
- 自检单条：`node "$SKILL/scripts/netguard.js" '<命令>'`（只判定，不联网）
- 离线装包放行：`--no-index` + 本地 `--find-links`，且无 `-i/--index-url`

## 常见故障

| 现象 | 原因 / 解法 |
|---|---|
| `NEED_CREDENTIALS` | 登录态过期，带 `--user` + `--pass-file` 重跑 |
| `NO_CHANNEL` | 控制台地址不对或账号无终端权限；删登录态重连 |
| `⚠️ 进入目标时出现报错` | 容器/pod 名写错，或该账号无 `pods/exec` 权限；先看 `env.txt` 里的实际名称 |
| 命令一直等到超时 | 后台进程持有 stdout（`kubectl exec` 常见），远端加 `setsid … < /dev/null &` 或 `nohup … > f 2>&1 &` 后立刻 `exit` |
| 输出被折行/截断 | 关键输出加 `\| cut -c1-120`；通道已用 400 列 |
| 等不到提示符 | 提示符可能不是 `$` 结尾，看 `cmdN.txt` 尾部实际字符；必要时加大 `SUGON_CMD_TIMEOUT` |
| `NO_PLAYWRIGHT` | 本机 `npm i playwright-core`，或设 `SUGON_NODE_PATH` |
| 找不到浏览器 | 设 `SUGON_BROWSER` 指向 Chrome/Edge |

## 文件清单

| 文件 | 用途 |
|---|---|
| `scripts/defaults.json` | 默认控制台 / 跳板机（换环境只改这里，**密码永不写这**） |
| `scripts/connect.js` | **入口**：登录 → 建通道 → 环境概览 → `--target` 跳转 |
| `scripts/core.js` | 会话内核（登录 / 劫持 WS / 发命令 / 前缀包装） |
| `scripts/grab.js` | 批量执行 `cmds.json`，自动套跳转前缀 |
| `scripts/sh.js` | 纯 WebSocket 单条命令，不启浏览器 |
| `scripts/netguard.js` | 出网闸（fail-closed，无开关） |
| `scripts/login.js` | 旧入口，等同 `connect.js` |
| `references/eshell-protocol.md` | 协议时序、帧格式、为什么别用 OCR |
| `references/local-env.md` | 内部环境实测备注（**交付客户时可删**） |

## 安全约定

- `~/.sugon-eshell/state.json` 是登录凭证，等同密码：不提交仓库、不放进 skill 包分发、不贴对话。
- 密码只经 `--pass-file`（读后即删）或环境变量传入，绝不写进脚本、`cmds.json`、文档、`defaults.json`。
- 不拿本通道执行自伤操作：`rm -rf`、`pkill -f <宽匹配>`。杀进程先 `netstat -tlnp` 取 PID 再精确 kill。
