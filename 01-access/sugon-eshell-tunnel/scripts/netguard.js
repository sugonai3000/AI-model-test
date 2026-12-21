// netguard.js —— 出网闸（fail-closed，没有开关）
//
// 原则：
//   1. 只认内网白名单，其余一律当外网；解析不出来（$变量等）也当外网 —— 无法确认就拒绝。
//   2. 不提供绕过开关。被拦下来只能人工处理。
//   3. 纯本机静态扫描，不产生任何网络流量（绝不用 ping/curl 去"试连通"，那本身就是外发）。
//
// 用法：
//   guard.assertAll(cmds)  批量前置扫描，命中即打印报告 + exit(3)，一条都不发
//   guard.assertOne(cmd)   单条扫描（grab.js / sh.js 发送前再核一次）
//   node netguard.js '<命令>'   手工自检，只判定、不执行、不联网
'use strict';

// ===== 内网白名单 =====
const INTERNAL_PATTERNS = [
  /^127\./,                                    // loopback
  /^10\./,                                     // RFC1918
  /^172\.(1[6-9]|2\d|3[01])\./,                // RFC1918
  /^192\.168\./,                               // RFC1918
  /^169\.254\./,                               // link-local
  /^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./,  // CGNAT
  /^173\.30\./,                                // 本集群 Calico pod 网段（流量不出集群）
  /^0\.0\.0\.0$/, /^::$/, /^::1$/,
  /^fe80:/i, /^fc[0-9a-f]{2}:/i, /^fd[0-9a-f]{2}:/i,
];
const INTERNAL_SUFFIX = /\.(local|lan|internal|intranet|corp|svc|cluster\.local)$/i;

/** 主机名 / 地址是否属于内网。无法确认一律 false（=当外网） */
function isInternalHost(raw) {
  if (!raw) return false;
  let h = String(raw).trim().toLowerCase();
  h = h.replace(/^[a-z][a-z0-9+.-]*:\/\//, ''); // 去 scheme
  h = h.replace(/^.*@/, '');                    // 去 user:pass@
  h = h.replace(/^\[|\]$/g, '');                // IPv6 方括号
  h = h.replace(/[/?#].*$/, '');                 // 先剥路径，否则 :port 后粘着路径剥不掉
  h = h.replace(/:\d+$/, '');                    // 再剥端口
  if (!h) return false;
  if (h === 'localhost' || h === 'localhost.localdomain') return true;
  if (INTERNAL_PATTERNS.some((re) => re.test(h))) return true;
  if (INTERNAL_SUFFIX.test(h)) return true;
  if (!/[.:]/.test(h)) return true;             // 无点主机名：bastion / p5c4 / node-1
  return false;                                  // 公网域名 / 公网 IP
}

// ===== 离线安装白名单（仅限可证明零出网）=====
// 同时满足：pip 的 install/download/wheel + --no-index + --find-links 指向本地路径 + 无索引参数。
// --no-index 下 pip 只能从本地取包，构建隔离想下载依赖时会直接失败而不是外发。
const RE_PIP_ACT = /\b(pip|pip3|pipx)\s+[^|;&\n]*?\b(install|download|wheel)\b|\bpython[0-9.]*\s+-m\s+pip\s+(install|download)\b/i;

function isOfflinePip(text) {
  if (!RE_PIP_ACT.test(text)) return false;
  if (!/--no-index\b/.test(text)) return false;
  if (/--?(?:extra-)?index-url\b/i.test(text)) return false;
  const m = text.match(/--find-links(?:=|\s+)(['"]?)([^\s'"]+)\1/);
  if (!m) return false;
  const p = m[2];
  if (/:\/\//.test(p)) return false;   // 远程链接不放行
  return /^[/.~]/.test(p);             // 必须本地路径
}

// ===== 动作级硬禁（跟目标地址无关，动作本身就是出网）=====
const HARD_RULES = [
  { re: /\b(pip|pip3|pipx)\s+[^|;&\n]*?\b(install|download|wheel)\b/i, why: 'pip 联网安装/下载', offlineOk: true },
  { re: /\bpython[0-9.]*\s+-m\s+pip\s+(install|download)\b/i, why: 'pip 联网安装/下载', offlineOk: true },
  { re: /\b(conda|mamba|micromamba)\s+(install|create|update|upgrade)\b/i, why: 'conda 联网解析与下载' },
  { re: /\b(npm|yarn|pnpm)\s+(i|install|add|ci|update)\b/i, why: 'npm/yarn 联网安装' },
  { re: /\b(apt|apt-get|yum|dnf|apk|zypper|pacman)\s+(-{1,2}[\w=-]+\s+)*(install|update|upgrade|add)\b/i, why: '系统包管理联网安装' },
  { re: /\b(docker|podman|nerdctl|crictl|ctr|skopeo)\s+(pull|push|login)\b/i, why: '镜像拉取/推送' },
  { re: /\b(docker|podman)\s+run\b/i, why: 'docker run 可能触发本地缺失镜像的拉取' },
  { re: /\b(huggingface-cli|hf)\s+(download|upload|login)\b/i, why: '模型下载/上传' },
  { re: /\bmodelscope\s+(download|upload)\b/i, why: '模型下载/上传' },
  { re: /\bgit\s+(clone|fetch|pull|push|ls-remote)\b/i, why: 'git 远端仓库操作' },
  { re: /\bgit\s+lfs\s+(pull|fetch)\b/i, why: 'git-lfs 联网下载' },
  { re: /\bgit\s+submodule\s+update\b/i, why: '子模块联网下载' },
  { re: /\b(export|declare\s+-x|setenv)\s+(https?|all|ftp)_proxy=/i, why: '设置外网代理' },
  { re: /\b(nc|ncat|netcat|socat|telnet|lftp|aria2c|websocat)\b/i, why: '裸 socket 连出（nc/socat/telnet 类一律禁）' },
  { re: /\b(curl|wget|fetch)\b[^\n]*\|\s*(sudo\s+)?(ba|z|k|da)?sh\b/i, why: '远程脚本下载即执行' },
  { re: /\b(curl|wget|fetch)\b[^\n]*\|\s*(sudo\s+)?python[0-9.]*/i, why: '远程脚本下载即执行' },
];

// ===== 网络类命令：目标 token 必须能确认是内网 =====
const NET_TOOLS = /\b(curl|wget|ssh|scp|sftp|rsync|grpcurl|ncat|nc|socat)\b/gi;

// 这些 flag 后面跟的是"值"而非目标地址，跳过（只收无歧义的）
const FLAGS_WITH_VALUE = new Set([
  '-o', '--output', '-O', '--output-document', '-H', '--header', '-d', '--data',
  '--data-binary', '--data-raw', '-X', '--request', '-w', '--write-out', '-e', '--referer',
  '-A', '--user-agent', '-u', '--user', '-b', '--cookie', '-c', '--cookie-jar',
  '-T', '--upload-file', '-F', '--form', '-E', '--cert', '--key', '-K', '--config',
  '-m', '--max-time', '--connect-timeout', '-r', '--range', '-x', '--proxy',
  '-p', '-P', '-J', '-S', '-n', '--identity-file', '--port', '--passphrase',
]);

const RE_SCHEME_URL = /\b(?:https?|ftps?|sftp|s3|oss|gs|hdfs|git|ssh|tcp|udp):\/\/[^\s'"`;|&<>)]+/gi;
const RE_IPV4_G = /\b\d{1,3}(?:\.\d{1,3}){3}\b/g;
const RE_IPV4 = /\b\d{1,3}(?:\.\d{1,3}){3}\b/;
const RE_USER_AT = /(?:^|[\s'"=])[\w.-]+@([\w.-]+)/g;
const RE_DOMAIN = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9-]+)*\.[a-z]{2,}(?::\d{1,5})?(?:\/.*)?$/i;
const RE_VAR = /^\$\{?[\w:.-]+\}?$/;

/** 带引号的简易分词：整个引号串算一个 token */
function tokenize(seg) {
  const tokens = [];
  const re = /"([^"]*)"|'([^']*)'|(\S+)/g;
  let m;
  while ((m = re.exec(seg))) {
    tokens.push(m[1] !== undefined ? m[1] : m[2] !== undefined ? m[2] : m[3]);
  }
  return tokens;
}

function looksLikeTarget(tok) {
  return tok.includes('://') || tok.includes('$') || RE_VAR.test(tok) || RE_IPV4.test(tok) ||
    /^[\w.-]+@[\w.-]+/.test(tok) || RE_DOMAIN.test(tok);
}

function checkTarget(tool, raw, add) {
  const v = String(raw).replace(/^['"]|['"]$/g, '');
  if (!v) return;
  if (v.includes('$')) { add('目标地址是变量，无法确认是否内网', `${tool} → ${v}`); return; }
  if (/^\d+$/.test(v)) return;                 // 纯数字端口
  if (!isInternalHost(v)) add('目标主机非内网', `${tool} → ${v.slice(0, 100)}`);
}

function scan(cmd, depth) {
  depth = depth || 0;
  const text = String(cmd == null ? '' : cmd);
  const hits = [];
  const add = (why, detail) => hits.push({ why, detail });

  // 1) 动作级硬禁（可证明零出网的本地离线安装放行）
  const offlinePip = isOfflinePip(text);
  for (const rule of HARD_RULES) {
    if (rule.offlineOk && offlinePip) continue;
    const m = rule.re.exec(text);
    if (m) add(rule.why, m[0].slice(0, 80));
  }

  // 2) 全文级：裸 IP / 带 scheme 的地址 / user@host，非内网即报
  for (const ip of text.match(RE_IPV4_G) || []) {
    if (!isInternalHost(ip)) add('命令中出现外网 IP', ip);
  }
  for (const url of text.match(RE_SCHEME_URL) || []) {
    if (!isInternalHost(url)) add('命令中出现外网地址', url.slice(0, 100));
  }
  for (const m of text.matchAll(RE_USER_AT)) {
    if (!isInternalHost(m[1])) add('user@host 里的主机不是内网', m[0].trim());
  }

  // 3) 网络类命令：逐个校验目标 token
  const tools = [...text.matchAll(NET_TOOLS)];
  for (let i = 0; i < tools.length; i++) {
    const tool = tools[i][0];
    const start = tools[i].index + tool.length;
    const end = i + 1 < tools.length ? tools[i + 1].index : text.length;
    const seg = text.slice(start, end).split(/[|;&\n]/)[0];
    let skipNext = false;
    for (const t of tokenize(seg)) {
      if (skipNext) { skipNext = false; continue; }
      if (t.startsWith('--') && t.includes('=')) {
        const val = t.slice(t.indexOf('=') + 1);
        if (looksLikeTarget(val)) checkTarget(tool, val, add);
        continue;
      }
      if (t.startsWith('-')) {
        if (FLAGS_WITH_VALUE.has(t)) skipNext = true;
        continue;
      }
      if (looksLikeTarget(t)) checkTarget(tool, t, add);
    }
  }

  // 4) 内嵌 base64 脚本：解出来再扫一遍（别把推荐的传脚本方式变成绕过通道）
  if (depth < 2 && /\bbase64\b[^\n]*(?:-d\b|--decode)|\bb64decode\b|\bfrombase64\b/i.test(text)) {
    const blobs = text.match(/[A-Za-z0-9+/]{16,}={0,2}/g) || [];
    for (const b of blobs.slice(0, 5)) {
      let dec = '';
      try { dec = Buffer.from(b, 'base64').toString('utf8'); } catch (e) { continue; }
      if (!dec || dec.length > 1000000) continue;
      if (!/^[\s\x20-\x7e\u3000-\u9fff]{1,200}$/.test(dec.slice(0, 200))) continue;  // 二进制块跳过
      for (const h of scan(dec, depth + 1)) add('内嵌 base64 脚本里：' + h.why, h.detail);
    }
  }

  // 5) 去重
  const seen = new Set();
  return hits.filter((h) => {
    const k = h.why + '||' + h.detail;
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
}

const BANNER = [
  '⛔ 已阻断：出网闸 netguard（无开关）',
  '   本通道默认拒绝任何出网动作：装包 / 下载模型 / 拉镜像 / git 远端 / 设代理 / 裸 socket。',
].join('\n');

function format(idx, cmd, hits) {
  const lines = ['', `  ✗ CMD${idx}: ${String(cmd).replace(/\s+/g, ' ').slice(0, 170)}`];
  for (const h of hits) lines.push(`      命中：${h.why}  【${h.detail}】`);
  return lines.join('\n');
}

/** 批量前置扫描：任一命中 → 打印报告 + exit(3)，一条都不发 */
function assertAll(cmds) {
  const blocked = [];
  (Array.isArray(cmds) ? cmds : []).forEach((c, i) => {
    const hits = scan(c);
    if (hits.length) blocked.push({ i: i + 1, cmd: c, hits });
  });
  if (!blocked.length) return true;
  console.error('\n' + BANNER);
  for (const b of blocked) console.error(format(b.i, b.cmd, b.hits));
  console.error('\n  整批已取消，一条都没有发到远端。');
  console.error('  需要联网 → 停下来问用户，由他决定走哪条合规通道，别自己找变通。');
  console.error("  单条自检：node scripts/netguard.js '<命令>'\n");
  process.exit(3);
}

/** 单条扫描：命中 → 打印 + exit(3) */
function assertOne(cmd) {
  const hits = scan(cmd);
  if (!hits.length) return true;
  console.error('\n' + BANNER);
  console.error(format(1, cmd, hits));
  console.error('\n  该命令未执行。\n');
  process.exit(3);
}

module.exports = { scan, assertAll, assertOne, isInternalHost, isOfflinePip, tokenize };

// ===== CLI 自检 =====
if (require.main === module) {
  const cmd = process.argv.slice(2).join(' ');
  if (!cmd) {
    console.log("用法: node netguard.js '<shell 命令>'   → 只判定，不执行、不联网");
    process.exit(0);
  }
  const hits = scan(cmd);
  if (!hits.length) {
    console.log('✅ 放行：未发现出网动作');
    if (isOfflinePip(cmd)) console.log('   ↳ 命中离线安装白名单：--no-index + 本地 --find-links，全程零出网');
  } else {
    console.log('⛔ 会阻断：');
    for (const h of hits) console.log(`   - ${h.why}  【${h.detail}】`);
    process.exit(1);
  }
}
