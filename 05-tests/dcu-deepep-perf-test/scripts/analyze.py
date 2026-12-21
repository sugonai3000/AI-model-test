#!/usr/bin/env python3
"""汇总 DeepEP 压测日志：带宽/延迟分布、按 seed 漂移、错误检查"""
import re, sys, statistics as st

DC = re.compile(r'\[rank (\d+)\] Dispatch \+ combine bandwidth: ([\d.]+) GB/s, avg_t=([\d.]+) us, min_t=([\d.]+) us, max_t=([\d.]+) us')
OP = re.compile(r'\[rank (\d+)\] Dispatch bandwidth: ([\d.]+) GB/s, avg_t=([\d.]+) us \| Combine bandwidth: ([\d.]+) GB/s, avg_t=([\d.]+) us')
SEED = re.compile(r'Testing with seed (\d+)')

def analyze(path, cold=2):
    dc, ops, seeds = [], [], []
    errs = []
    with open(path, errors='replace') as f:
        for line in f:
            if 'Traceback' in line or 'AssertionError' in line or re.search(r'Error: seed=', line):
                errs.append(line.strip()[:160])
            m = SEED.search(line)
            if m: seeds.append(int(m.group(1)))
            m = DC.search(line)
            if m: dc.append((int(m.group(1)), float(m.group(2)), float(m.group(3)), float(m.group(4)), float(m.group(5))))
            m = OP.search(line)
            if m: ops.append((int(m.group(1)), float(m.group(2)), float(m.group(3)), float(m.group(4)), float(m.group(5))))
    warm = dc[cold:]
    print(f'--- {path.split("/")[-1]} ---')
    print(f'seeds={len(seeds)} (0..{seeds[-1] if seeds else "-"})  d+c 迭代={len(dc)}  单次 dispatch/combine 采样={len(ops)}')
    if warm:
        bw = [x[1] for x in warm]; av = [x[2] for x in warm]
        mn = [x[3] for x in warm]; mx = [x[4] for x in warm]
        print(f'd+c(去冷启动) 带宽 均值={st.mean(bw):.2f} GB/s  最低={min(bw):.2f}  最高={max(bw):.2f}')
        print(f'd+c(去冷启动) avg_t 均值={st.mean(av):.1f} us  最好={min(av):.1f}  最差={max(av):.1f}')
        print(f'd+c 单次 min_t 均值={st.mean(mn):.1f} us ; max_t 均值={st.mean(mx):.1f} us ; max_t 峰值={max(mx):.1f} us')
        if cold: print(f'冷启动前 {cold} 次: ' + ', '.join(f'{x[1]:.1f}GB/s/{x[2]:.0f}us' for x in dc[:cold]))
    if ops:
        d = [x[1] for x in ops]; dl = [x[2] for x in ops]; c = [x[3] for x in ops]; cl = [x[4] for x in ops]
        print(f'dispatch: 带宽均值={st.mean(d):.2f} GB/s (最低 {min(d):.2f})  avg_t 均值={st.mean(dl):.1f} us')
        print(f'combine : 带宽均值={st.mean(c):.2f} GB/s (最低 {min(c):.2f})  avg_t 均值={st.mean(cl):.1f} us')
    print(f'错误/断言命中: {len(errs)}')
    for e in errs[:5]: print('   ', e)

for p in sys.argv[1:]:
    analyze(p)