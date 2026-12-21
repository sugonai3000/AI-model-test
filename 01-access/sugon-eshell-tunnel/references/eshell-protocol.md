# 曙光 AI Console 6 E-Shell 通道协议

记录 Web 终端背后实际使用的协议，便于脱离浏览器直接驱动，或排查"为什么截图 OCR 不准"。

## 1. 页面与通道

| 项 | 值 |
|---|---|
| 控制台 | `http://<console>:6080/ac/console6/index.html#/space/shell` |
| WebSocket | `ws://<console>:6080/eshell/netty?token=webshell` |
| 登录 REST | `POST http://<console>:6080/2000000/eshell/base/v1/login` |
| 认证方式 | 浏览器的 **Cookie**（CAS SSO 会话），WS 握手和 REST 都要带 |

WS 握手时必须带 `Cookie` 和 `Origin: http://<console>:6080`，否则被拒。

## 2. 一次会话的时序

```
客户端                          E-Shell 服务
  |-- WS 连接 /eshell/netty?token=webshell -->|
  |<-- {"type":"client_id","data":{"id":"..."}} --|   ① 服务端先给一个 clientId
  |-- POST /2000000/eshell/base/v1/login ------>|   ② 用 clientId 申请 SSH 会话
  |     clientId=<id>&host=<目标IP>&port=22
  |     &ptySizeMap={"col":400,"row":120,"hp":0,"wp":0}
  |     &sshList=<目标IP>:22&scene=eshell&specifyingHost=false
  |<-- {"code":"0", ...} ---------------------|   ③ code=0 即登录成功
  |<-- {clientId:{messageType:"ShellResultMessage",data:"..."}} |  ④ 终端输出帧
  |-- 发送命令行（**纯文本 + \r**）------------>|
```

要点：

- 第 ② 步不带 `service` 之类的参数也能过，但 **必须带 Cookie**，否则 401。
- `host` 决定登录哪台机器，`sshList` 与之保持一致；`specifyingHost=false` 表示按传入 host 连。
- 第 ④ 步的帧是嵌套结构：外层 key 就是 `clientId`，内层 `messageType === 'ShellResultMessage'` 时 `data` 才是终端正文（含 ANSI 转义）。
- 发送命令时把 `\r` 一起发出去，**不要逐字符 type**。早期用 `page.keyboard.type(cmd, {delay: 12})` 会被终端吞字，调大到 70ms 才稳定；直接 `ws.send(cmd + '\r')` 最可靠。

## 3. 两种驱动方式

### A. Playwright 驱动浏览器（推荐）

优点：登录态自动维持、无需手工处理 SSO、能顺手截图；缺点：要本机有 Edge/Chrome。

拦截 WS 的核心技巧是在页面脚本执行前替换构造函数：

```js
await ctx.addInitScript(() => {
  const O = window.WebSocket;
  class W extends O {
    constructor(...a) { super(...a); if (String(a[0]).includes('/eshell/netty')) window.__ws = this; }
  }
  window.WebSocket = W;
});
```

然后在 Node 侧 `page.on('websocket')` 收 `framereceived`，把 `ShellResultMessage.data` 累积成缓冲区；当缓冲区重新出现 shell 提示符（正则 `/\]\$ $/`）时认为该条命令结束。

### B. 纯 ws 客户端

优点：轻、快、不起浏览器；缺点：要自己从 `state.json` 取 cookie，cookie 过期需重新登录。

见 `scripts/sh.js`。需要 `npm i ws`。

## 4. 登录（CAS SSO）

页面会 302 到 `/sso/login`，表单含 `username` / `password` / 隐藏域 `execution`，`execution` 是 JWT。

- **推荐**：用 Playwright 填表 + 点 `#submitBtn`，登录成功后 `ctx.storageState({path:'state.json'})` 存下来复用（`scripts/core.js` 的 `openSession`，`connect.js` 调用它）。
- **纯脚本**路径（在无浏览器环境时）：`GET /sso/login` 取 `execution`，密码用页面 JS 里的 RSA 公钥做 **PKCS#1 v1.5** 加密后提交（`scripts/enc.py`）。这条路径容易踩缺 `service` 参数导致 401，用浏览器更省事。

注意：`state.json` 里是有效 cookie，**等同于登录凭证**，不要提交进代码仓库、不要贴到聊天里。

## 5. 为什么不要用截图 OCR

- 终端是 xterm canvas，截图后 OCR 会把 `0/O`、`l/1/|`、`-/_` 混淆，命令输出里的 IP、md5、端口全部可能读错。
- 长输出会折行、截断，翻页历史拿不到。
- 一旦读错就基于错数据做判断（曾把 `140/141` 分片、`30001` 端口读错，白排查很久）。

用本通道拿原始文本，长度、字节都精确。

## 6. 终端尺寸

`ptySizeMap` 里 `col` 设大一点（如 400）能显著减少长输出折行；`row` 设 120 足够。若做 `grep`/`ls -l` 解析，折行是最常见的干扰源。
