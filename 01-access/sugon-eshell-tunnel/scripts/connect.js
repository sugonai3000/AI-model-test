#!/usr/bin/env node
// connect.js —— 一条命令打通：登录 → 建通道 → 环境概览 →（可选）跳进指定主机/容器/pod
//
// 默认环境在 scripts/defaults.json（控制台地址、默认主机），不用每次带参数。
//
// 用法：
//   node scripts/connect.js                                  # 直接连默认环境，列主机/容器清单
//   node scripts/connect.js --target pod:glm53-xxx-kqh7b     # 跳到 pod
//   node scripts/connect.js --target pod:ns/名称             # 带 namespace
//   node scripts/connect.js --target docker:op_test_p5c4     # 跳到 docker 容器
//   node scripts/connect.js --target ssh:p5c4                # 跳到另一台机器
//   node scripts/connect.js --enter '任意进入命令'            # 原样执行
//
// 登录态过期才需要凭据：--user <名> --pass-file <文件>（密码读后即删）
// 产物：env.txt（主机/用户/IP/容器清单）、target.txt（进入目标后的验证）、target.json（供 grab.js 自动套前缀）
'use strict';

const fs = require('fs');
const guard = require('./netguard');

const A = (() => {
  const o = {};
  const v = process.argv.slice(2);
  for (let i = 0; i < v.length; i++) {
    if (!v[i].startsWith('--')) continue;
    o[v[i].slice(2)] = v[i + 1] && !v[i + 1].startsWith('--') ? v[++i] : 'true';
  }
  return o;
})();

/** 密码来源：--pass-file > SUGON_PASS_FILE > --pass > SUGON_PASS。文件读完立即删除 */
function readPass() {
  const f = A['pass-file'] || process.env.SUGON_PASS_FILE;
  if (f) {
    const p = fs.readFileSync(f, 'utf8').replace(/\r?\n$/, '');
    try { fs.unlinkSync(f); } catch (e) { /* ignore */ }
    return p;
  }
  return A.pass || process.env.SUGON_PASS || '';
}

/**
 * 把 --target 简写翻译成"进入命令"和"批量执行前缀"。
 * 前缀用 `-i`（不要 `-it`）：grab 是管道场景，没有 tty。
 */
function resolveTarget(t) {
  if (!t) return { enter: '', prefix: '', label: '' };
  const m = /^(pod|k8s|docker|ssh):(.+)$/.exec(t);
  if (!m) return { enter: t, prefix: '', label: '自定义命令' };
  const kind = m[1];
  const v = m[2].trim();
  if (kind === 'ssh') {
    // ssh 的批量前缀不带 bash -lc：整段命令会被空格拆开，wrap() 里改用管道交给远端 bash
    return { enter: `ssh ${v}`, prefix: `ssh ${v}`, label: `主机 ${v}` };
  }
  if (kind === 'docker') {
    return { enter: `docker exec -it ${v} bash`, prefix: `docker exec -i ${v} bash -lc`, label: `容器 ${v}` };
  }
  const [ns, name] = v.includes('/') ? v.split('/') : ['', v];
  const nsArg = ns ? `-n ${ns} ` : '';
  return {
    enter: `kubectl ${nsArg}exec -it ${name} -- bash`,
    prefix: `kubectl ${nsArg}exec -i ${name} -- bash -lc`,
    label: `pod ${ns ? ns + '/' : ''}${name}`,
  };
}

// 探路命令：只读、带兜底，任何环境都能返回
const PROBE = [
  'hostname',
  'whoami; hostname -I 2>/dev/null; pwd',
  "command -v docker >/dev/null 2>&1 && docker ps --format 'table {{.Names}}\\t{{.Image}}\\t{{.Status}}' 2>&1 | head -25 || echo '(没有 docker)'",
  "command -v kubectl >/dev/null 2>&1 && kubectl get pods -o wide 2>&1 | head -25 || echo '(没有 kubectl)'",
];

(async () => {
  const pass = readPass();          // 先读先删，别让密码文件在后续步骤里残留
  const t = resolveTarget(A.target || A.enter || '');
  guard.assertAll(PROBE);
  if (t.enter) guard.assertOne(t.enter);

  const { openSession, DEFAULTS } = require('./core');
  const s = await openSession({
    console: A.console, user: A.user, pass, shell: A.shell, state: A.state,
  });
  console.log(`✅ 通道就绪：${s.base}${s.prompt ? '' : '（未看到提示符，仍继续）'}`);

  const blocks = [];
  for (const c of PROBE) {
    const out = (await s.send(c, 60)).trim();
    blocks.push(`$ ${c}\n${out}`);
  }
  const envText = `# 控制台 ${s.base}\n# 采集时间 ${new Date().toISOString()}\n\n${blocks.join('\n\n---\n\n')}\n`;
  fs.writeFileSync('env.txt', envText, 'utf8');
  console.log('\n' + envText);

  const targetFile = { enter: '', prefix: '', label: '', updated: new Date().toISOString() };
  if (t.enter) {
    console.log(`\n=== 进入目标（${t.label}）===\n$ ${t.enter}`);
    const pre = (await s.send(t.enter, 90)).trim();
    console.log(pre);
    const check = (await s.send('hostname; whoami; pwd', 60)).trim();
    console.log(`\n=== 目标验证 ===\n${check}`);
    fs.writeFileSync('target.txt', `$ ${t.enter}\n${pre}\n\n$ hostname; whoami; pwd\n${check}\n`, 'utf8');
    const bad = /command not found|No such (file|container|object)|permission denied|Error response|Cannot connect/i.test(check + pre);
    console.log(bad ? '⚠️ 进入目标时出现报错，核对目标名称' : '✅ 已进入目标');
    targetFile.enter = t.enter;
    targetFile.prefix = bad ? '' : t.prefix;
    targetFile.label = t.label;
  }
  fs.writeFileSync('target.json', JSON.stringify(targetFile, null, 1), 'utf8');

  fs.writeFileSync('.sugon-conn.json', JSON.stringify({
    console: s.base,
    shell: s.shell,
    user: A.user || process.env.SUGON_USER || '',
    host: A.host || DEFAULTS.host || '',
    enter: t.enter,
    updated: new Date().toISOString(),
  }, null, 1), 'utf8');

  await s.close();

  if (targetFile.prefix) {
    console.log('\n接下来 grab.js 会自动给每条命令套这个前缀：');
    console.log(`   ${targetFile.prefix} "<命令>"     （加 --raw 可关掉）`);
  } else {
    console.log('\n下一步：要进容器/pod 就加 --target pod:<名称> / docker:<名称> / ssh:<主机>；');
    console.log('        只想跑命令就直接写 cmds.json，再 node scripts/grab.js');
  }
})().catch((e) => {
  const hint = {
    NEED_CREDENTIALS: '登录态过期 → 加 --user <用户名> --pass-file <密码文件> 再跑一次',
    NO_CHANNEL: '检查控制台地址与账号的终端权限；必要时删掉登录态文件重连',
    NO_PLAYWRIGHT: '本机执行 npm i playwright-core',
    NO_CONSOLE: '在 scripts/defaults.json 填 console，或加 --console',
    SEND_FAILED: '重跑 connect.js 刷新登录态',
  }[e.code] || '';
  console.error(`\n❌ ${e.message}${hint ? '\n   ↳ ' + hint : ''}`);
  process.exit(e.code === 'NEED_CREDENTIALS' ? 4 : 1);
});
