// sh.js —— 纯 WebSocket 单条命令（不开浏览器），适合"只查一条"。依赖 npm i ws + 已有的 state.json
// 用法：node scripts/sh.js '<命令>' [目标主机IP]
//   控制台地址与默认主机取自 .sugon-conn.json（connect.js 生成），也可用 SUGON_CONSOLE / SUGON_HOST 覆盖
'use strict';

const fs = require('fs');
const WebSocket = require('ws');

const CMD = process.argv[2] || 'echo hi';
require('./netguard').assertOne(CMD);   // 命中出网动作直接退，命令不发出去

const core = require('./core');
const conn = core.readConn();           // 没有 .sugon-conn.json 时用 scripts/defaults.json 兜底
const STATE = core.statePath();
const BASE = String(process.env.SUGON_CONSOLE || conn.console || '').replace(/\/+$/, '');
const HOST = process.argv[3] || process.env.SUGON_HOST || conn.host || core.DEFAULTS.host || '';

if (!BASE) { console.error('缺少控制台地址：先跑 connect.js，或设 SUGON_CONSOLE'); process.exit(1); }
if (!HOST) { console.error('缺少目标主机：node scripts/sh.js \'<命令>\' <主机IP>（或设 SUGON_HOST）'); process.exit(1); }
if (!fs.existsSync(STATE)) { console.error(`缺少 ${STATE}：先跑 connect.js 登录一次`); process.exit(4); }

const cookie = JSON.parse(fs.readFileSync(STATE, 'utf8')).cookies
  .map((c) => `${c.name}=${c.value}`).join('; ');
const COLS = 400, ROWS = 120;   // 宽屏，减少长输出折行

const strip = (s) => String(s)
  .replace(/\x1b\][^\x07]*\x07/g, '')
  .replace(/\x1b\[[0-9;?]*[a-zA-Z]/g, '')
  .replace(/\r/g, '');

const ws = new WebSocket(`${BASE.replace('http', 'ws')}/eshell/netty?token=webshell`, {
  headers: { Cookie: cookie, Origin: BASE },
});

let out = '', phase = 'wait', quiet = null;

function settle() {
  const text = strip(out);
  fs.writeFileSync('out.txt', text, 'utf8');
  process.stdout.write(text);
  process.exit(0);
}

function onQuiet() {
  if (phase === 'ready') {
    phase = 'run';
    out = '';
    ws.send(CMD + '\r');
  } else if (phase === 'run') {
    settle();   // 输出安静 1.2s 视为结束
  }
}

ws.on('message', async (d) => {
  let m;
  try { m = JSON.parse(d.toString()); } catch (e) { return; }

  // ① 服务端下发 clientId → 立刻 POST 登录，告诉它连哪台机器
  if (m.type === 'client_id') {
    const body = new URLSearchParams({
      clientId: m.data.id,
      host: HOST,
      port: '22',
      ptySizeMap: JSON.stringify({ col: COLS, row: ROWS, hp: 0, wp: 0 }),
      sshList: `${HOST}:22`,
      scene: 'eshell',
      specifyingHost: 'false',
    });
    const r = await fetch(`${BASE}/2000000/eshell/base/v1/login`, {
      method: 'POST',
      headers: { Cookie: cookie, 'Content-Type': 'application/x-www-form-urlencoded' },
      body: body.toString(),
    });
    const t = await r.text();
    if (!t.includes('"code":"0"')) { console.error('LOGIN FAIL: ' + t); process.exit(1); }
    phase = 'wait';
    return;
  }

  // ② 终端输出帧：{ clientId: { messageType: 'ShellResultMessage', data: '...' } }
  const c = m.clientId;
  if (!c || c.messageType !== 'ShellResultMessage') return;
  out += c.data || '';
  if (/\[[^\]]*@[^\]]*\]\$ $/.test(strip(out)) && phase === 'wait') phase = 'ready';
  clearTimeout(quiet);
  quiet = setTimeout(onQuiet, 1200);
});

ws.on('error', (e) => { console.error('ERR ' + e.message); process.exit(1); });
setTimeout(() => { console.error('TIMEOUT phase=' + phase); settle(); }, 40000);
