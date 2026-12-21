// core.js —— E-Shell 会话内核：登录 CAS SSO → 劫持 WebSocket → 发命令收纯文本
// 被 connect.js / grab.js 复用；playwright-core 延迟加载，保证出网闸先跑（先拦，后连）。
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');

// 默认环境（控制台地址、默认主机），换环境只改 defaults.json
const DEFAULTS = (() => {
  try { return JSON.parse(fs.readFileSync(path.join(__dirname, 'defaults.json'), 'utf8')); } catch (e) { return {}; }
})();

const POLL_MS = 400;
// 提示符判据：以 ] $ / $ / # / % / > 结尾（兼容 [user@host dir]$ 、root@box:/# ）
const PROMPT_RE = /[\]$#%>]\s*$/;

const strip = (s) => String(s == null ? '' : s)
  .replace(/\x1b\][^\x07]*\x07/g, '')      // OSC
  .replace(/\x1b\[[0-9;?]*[a-zA-Z]/g, '')  // CSI
  .replace(/\r/g, '');

function fail(code, msg) {
  const e = new Error(msg);
  e.code = code;
  return e;
}

/** 去掉 PTY 把命令原样回显的那一行（噪音，不是结果） */
function deEcho(text, cmd) {
  const c = String(cmd == null ? '' : cmd).trim();
  const nl = text.indexOf('\n');
  if (!c || nl < 0) return text;
  const first = text.slice(0, nl).replace(/\s+$/, '');
  if (first === c || first.endsWith(c)) return text.slice(nl + 1);
  return text;
}

/** 去掉结尾那行 shell 提示符（形如 [USER@bastion ~]$ / root@ctr:/#） */
function stripPromptTail(t) {
  const isPrompt = (s) => s.length <= 120 && !s.includes('\n') && s.includes('@') && PROMPT_RE.test(s.trimEnd());
  const trimmed = t.trimEnd();
  if (isPrompt(trimmed)) return '';            // 整段就只有提示符（命令无输出）
  const i = t.lastIndexOf('\n');
  if (i < 0) return t;
  if (isPrompt(t.slice(i + 1))) return t.slice(0, i + 1 < t.length ? i + 1 : i);
  return t;
}

function loadPlaywright() {
  const mods = ['playwright-core', 'playwright'];
  for (const m of mods) {
    try { return require(m); } catch (e) { /* 继续找 */ }
    if (process.env.SUGON_NODE_PATH) {
      try { return require(require('path').join(process.env.SUGON_NODE_PATH, m)); } catch (e) { /* 继续找 */ }
    }
  }
  throw fail('NO_PLAYWRIGHT', '缺少 playwright-core（本机执行 `npm i playwright-core`，或用 SUGON_NODE_PATH 指向已装好的 node_modules）');
}

/** 找本机 Chrome/Edge。SUGON_BROWSER / EDGE_PATH 优先。找不到返回 ''（交给 playwright 自带浏览器） */
function findBrowser() {
  const env = process.env.SUGON_BROWSER || process.env.EDGE_PATH;
  if (env) return env;
  const cands = {
    win32: [
      'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
      'C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe',
      'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
      'C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe',
    ],
    darwin: [
      '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
      '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
      '/Applications/Chromium.app/Contents/MacOS/Chromium',
    ],
    linux: [
      '/usr/bin/google-chrome', '/usr/bin/microsoft-edge',
      '/usr/bin/chromium', '/usr/bin/chromium-browser', '/snap/bin/chromium',
    ],
  }[process.platform] || [];
  for (const p of cands) if (fs.existsSync(p)) return p;
  return '';
}

/** 上次连接参数（不含密码），由 connect.js 写入 */
function readConn() {
  try { return JSON.parse(fs.readFileSync('.sugon-conn.json', 'utf8')); } catch (e) { return DEFAULTS; }
}

/**
 * 登录态文件位置：$SUGON_STATE > ./state.json > ~/.sugon-eshell/state.json
 * 落在家目录，凭证就不会被打包分发给客户。
 */
function statePath() {
  if (process.env.SUGON_STATE) return process.env.SUGON_STATE;
  if (fs.existsSync('state.json')) return 'state.json';
  const dir = path.join(os.homedir(), '.sugon-eshell');
  try { fs.mkdirSync(dir, { recursive: true }); } catch (e) { /* ignore */ }
  return path.join(dir, 'state.json');
}

/**
 * 打开一条可用通道。
 * opts: { console, shell, state, user, pass, browser }
 * 返回 { send(cmd, polls), close(), base, shell, prompt, loggedIn }
 */
async function openSession(opts) {
  opts = opts || {};
  const conn = readConn();
  const BASE = String(opts.console || process.env.SUGON_CONSOLE || conn.console || DEFAULTS.console || '').replace(/\/+$/, '');
  if (!BASE) throw fail('NO_CONSOLE', '缺少控制台地址（--console http://<控制台>:6080 或 SUGON_CONSOLE）');
  const SHELL = opts.shell || process.env.SUGON_SHELL || conn.shell || `${BASE}/ac/console6/index.html#/space/shell`;
  const STATE = opts.state || statePath();
  const USER = opts.user || process.env.SUGON_USER || conn.user || DEFAULTS.user || '';
  const PASS = opts.pass || process.env.SUGON_PASS || '';
  const EXE = opts.browser || findBrowser();

  const { chromium } = loadPlaywright();
  const launchOpts = { headless: true, args: ['--no-sandbox', '--disable-dev-shm-usage'] };
  if (EXE) launchOpts.executablePath = EXE;
  const browser = await chromium.launch(launchOpts);

  const ctxOpts = { viewport: { width: 1500, height: 950 }, locale: 'zh-CN' };
  if (fs.existsSync(STATE)) ctxOpts.storageState = STATE;
  const ctx = await browser.newContext(ctxOpts);

  // 页面脚本执行前替换 WebSocket，把 eshell 那条通道挂到 window.__ws
  await ctx.addInitScript(() => {
    const O = window.WebSocket;
    class W extends O {
      constructor(...a) {
        super(...a);
        if (String(a[0]).includes('/eshell/netty')) window.__ws = this;
      }
    }
    window.WebSocket = W;
  });

  const page = await ctx.newPage();
  let sock = null, buf = '', lastFrame = Date.now();

  page.on('websocket', (ws) => {
    if (!ws.url().includes('/eshell/netty')) return;
    sock = ws;
    ws.on('framereceived', (e) => {
      try {
        const m = JSON.parse(String(e.payload));
        const c = m && m.clientId;
        if (c && c.messageType === 'ShellResultMessage') {
          buf += c.data || '';
          lastFrame = Date.now();
        }
      } catch (err) { /* 非终端帧，忽略 */ }
    });
  });

  const close = async () => { try { await browser.close(); } catch (e) { /* ignore */ } };
  const gotoShell = async () => {
    try { await page.goto(SHELL, { waitUntil: 'domcontentloaded', timeout: 45000 }); } catch (e) { /* ignore */ }
  };

  await gotoShell();

  // 判断是否掉到 SSO 登录页
  let needLogin = false;
  await page.waitForTimeout(3000);
  for (let i = 0; i < 4; i++) {
    if (page.url().includes('/sso/login') || (await page.locator('#username').count().catch(() => 0)) > 0) {
      needLogin = true;
      break;
    }
    await page.waitForTimeout(1200);
  }

  let loggedIn = false;
  if (needLogin) {
    if (!USER || !PASS) {
      await close();
      throw fail('NEED_CREDENTIALS', `登录态缺失或已过期（控制台 ${BASE}），需要用户名和密码`);
    }
    process.stderr.write('→ CAS SSO 登录中…\n');
    await page.waitForSelector('#username', { timeout: 20000 });
    await page.fill('#username', USER);
    await page.fill('#password', PASS);
    await Promise.all([
      page.waitForNavigation({ timeout: 30000 }).catch(() => {}),
      page.click('#submitBtn'),
    ]);
    await page.waitForTimeout(8000);
    await ctx.storageState({ path: STATE }).catch(() => {});
    sock = null; buf = '';
    await gotoShell();
    loggedIn = true;
  }

  // 等通道就绪（WS 连上 + 出现 shell 提示符）
  for (let i = 0; i < 90 && !sock; i++) await page.waitForTimeout(500);
  if (!sock) {
    const url = page.url();
    await close();
    throw fail('NO_CHANNEL', `没连上终端通道（当前页面 ${url}）。检查控制台地址与账号的终端权限；必要时删掉 ${STATE} 重连`);
  }
  let prompt = false;
  for (let i = 0; i < 40; i++) {
    if (PROMPT_RE.test(strip(buf).slice(-200))) { prompt = true; break; }
    await page.waitForTimeout(500);
  }
  await ctx.storageState({ path: STATE }).catch(() => {});   // 回写刷新后的 cookie

  /** 发一条命令，返回剥掉转义后的纯文本。polls=轮询次数（每次 400ms） */
  async function send(cmd, polls) {
    if (!sock) throw fail('NO_CHANNEL', '通道已断开，重新跑 connect.js');
    buf = '';
    lastFrame = Date.now();
    try {
      // 整条一次性发送 + 回车；逐字符 type 会被终端吞字
      await page.evaluate((c) => window.__ws.send(c + '\r'), String(cmd));
    } catch (e) {
      throw fail('SEND_FAILED', 'WS 发送失败（登录态可能刚过期），重跑 connect.js');
    }
    const n = Number(polls || process.env.SUGON_CMD_TIMEOUT || 900);
    for (let k = 0; k < n; k++) {
      await page.waitForTimeout(POLL_MS);
      const s = strip(buf);
      // 双判据：回到提示符 + 输出已安静 500ms
      if (k > 2 && Date.now() - lastFrame > 500 && PROMPT_RE.test(s.slice(-200))) {
        return stripPromptTail(deEcho(s, cmd)).replace(/\n{3,}$/, '\n').trimEnd();
      }
    }
    return stripPromptTail(deEcho(strip(buf), cmd)).trimEnd() + '\n[⚠️ 未等到提示符，输出可能不完整]';
  }

  return { send, close, base: BASE, shell: SHELL, prompt, loggedIn, url: () => page.url() };
}

/**
 * 把命令包成「前缀 + base64 解码执行」，零转义风险（命令里有引号也不会坏）。
 * ssh 与 exec 两种前缀的传参方式不同：
 *   ssh host   →  `ssh host "echo <b64> | base64 -d | bash"`   （参数会被空格拆分，必须整段作为一条）
 *   exec 型    →  `kubectl exec -i p -- bash -lc "$(echo <b64> | base64 -d)"`
 */
function wrap(prefix, cmd) {
  if (!prefix) return String(cmd == null ? '' : cmd);
  const b64 = Buffer.from(String(cmd == null ? '' : cmd), 'utf8').toString('base64');
  if (/^ssh\s/.test(prefix)) return `${prefix} "echo ${b64} | base64 -d | bash"`;
  return `${prefix} "$(echo ${b64} | base64 -d)"`;
}

module.exports = { openSession, strip, fail, findBrowser, readConn, statePath, DEFAULTS, wrap };
