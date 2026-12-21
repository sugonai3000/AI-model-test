// grab.js —— 批量执行：读 cmds.json（JSON 字符串数组），逐条发到远端，写 cmdN.txt / all.txt
// 用法：先 connect.js 打通一次（要进容器就带 --target），然后  node scripts/grab.js
// 若当前目录有 target.json（connect.js 生成），会自动给每条命令套上跳转前缀；加 --raw 或 SUGON_RAW=1 可关掉
'use strict';

const fs = require('fs');
const guard = require('./netguard');   // 先闸门，后连远端

const CMDS = process.env.SUGON_CMDS || 'cmds.json';
let raw = [];
try {
  raw = JSON.parse(fs.readFileSync(CMDS, 'utf8'));
} catch (e) {
  console.error(`读不到 ${CMDS}：需要一个 JSON 字符串数组，例如 ["hostname","df -h"]`);
  process.exit(1);
}
if (!Array.isArray(raw) || !raw.length) {
  console.error(`${CMDS} 需要是非空字符串数组`);
  process.exit(1);
}

guard.assertAll(raw);   // 命中出网动作 → 整批取消，一条都不发

// 跳转前缀（把命令送进 pod / 容器 / 另一台机器执行）
let target = {};
try { target = JSON.parse(fs.readFileSync('target.json', 'utf8')); } catch (e) { /* 没有就不加前缀 */ }
const usePrefix = !!target.prefix && !process.env.SUGON_RAW && !process.argv.includes('--raw');
const cmds = usePrefix ? raw.map((c) => require('./core').wrap(target.prefix, c)) : raw;

console.log(`netguard: 通过（${raw.length} 条命令，未发现出网动作）`);
if (usePrefix) console.log(`跳转前缀：${target.prefix}  （--raw 可关掉）`);

const TIMEOUT = Number(process.env.SUGON_CMD_TIMEOUT || 900);   // 轮询次数 × 400ms

(async () => {
  const { openSession } = require('./core');
  const s = await openSession({});
  console.log(`通道就绪：${s.base}${s.prompt ? '' : '（未看到提示符，继续尝试）'}`);

  const all = [];
  for (let i = 0; i < cmds.length; i++) {
    guard.assertOne(raw[i]);   // 纵深防御：发送前再核一次原始命令
    const txt = await s.send(cmds[i], TIMEOUT);
    fs.writeFileSync(`cmd${i + 1}.txt`, txt, 'utf8');
    all.push(`${usePrefix ? `# 经 ${target.label} 执行\n` : ''}${txt}`);
    console.log(`--- CMD${i + 1} 完成，${txt.length} 字符 ---`);
  }
  fs.writeFileSync('all.txt', all.join('\n\n=====\n\n'), 'utf8');
  await s.close();
  console.log('全部完成：all.txt / cmdN.txt');
})().catch((e) => {
  const hint = {
    NEED_CREDENTIALS: '登录态过期 → 先跑 node scripts/connect.js --user <用户名> --pass-file <文件>',
    NO_CHANNEL: '通道没建起来 → 先跑 connect.js 确认控制台地址和账号',
    NO_PLAYWRIGHT: '本机执行 npm i playwright-core',
    NO_CONSOLE: '在 scripts/defaults.json 填 console，或先跑 connect.js --console',
  }[e.code] || '';
  console.error(`\n❌ ${e.message}${hint ? '\n   ↳ ' + hint : ''}`);
  process.exit(e.code === 'NEED_CREDENTIALS' ? 4 : 1);
});
