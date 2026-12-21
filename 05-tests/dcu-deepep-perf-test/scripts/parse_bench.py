#!/usr/bin/env python3
"""汇总 DeepEP 单测日志（test_intranode.py 高吞吐 / test_low_latency.py 低延迟）。

用法: python3 parse_bench.py <log> [<log> ...]

- 高吞吐日志：提取 "[tuning] Best dispatch (FP8|BF16): ..." 与 "[tuning] Best combine: ..."
- 低延迟日志：提取 "[rank N] Dispatch bandwidth ... | Combine bandwidth ..." 与
  "[rank N] Dispatch + combine bandwidth: ..."，按 rank 汇总 min~max 区间
  （与《DeepEP 性能测试报告_v1.0》表格口径一致：min_t 取最小值、max_t 取最大值）
- 同时扫描 Traceback / AssertionError / hash 校验失败等错误行
"""
import re
import sys

RE_BEST_DISP = re.compile(
    r'Best dispatch \((FP8|BF16|FP16)\):\s*SMs\s*(\d+),\s*NVL chunk\s*(\S+),\s*'
    r'([\d.]+)\s*GB/s\s*\((\w+)\),\s*t:\s*([\d.]+)\s*us'
)
RE_BEST_COMB = re.compile(
    r'Best combine:\s*SMs\s*(\d+),\s*NVL chunk\s*(\S+):\s*'
    r'([\d.]+)\s*GB/s\s*\((\w+)\),\s*t:\s*([\d.]+)\s*us'
)
RE_OP = re.compile(
    r'\[rank (\d+)\] Dispatch bandwidth: ([\d.]+) GB/s, avg_t=([\d.]+) us \| '
    r'Combine bandwidth: ([\d.]+) GB/s, avg_t=([\d.]+) us'
)
RE_DC = re.compile(
    r'\[rank (\d+)\] Dispatch \+ combine bandwidth: ([\d.]+) GB/s, avg_t=([\d.]+) us, '
    r'min_t=([\d.]+) us, max_t=([\d.]+) us'
)
RE_ERR = re.compile(
    r'Traceback|AssertionError|RuntimeError|CUDA error|HIP error|VMFault|'
    r'hash[^\n]{0,20}(mismatch|fail)|Error: seed=',
    re.IGNORECASE,
)


def parse(path):
    best, ops, dc, errs = [], [], [], []
    with open(path, errors='replace') as f:
        for ln in f:
            m = RE_BEST_DISP.search(ln)
            if m:
                best.append(('dispatch ' + m.group(1),
                             'SMs %s, NVL chunk %s' % (m.group(2), m.group(3)),
                             float(m.group(4)), float(m.group(6))))
                continue
            m = RE_BEST_COMB.search(ln)
            if m:
                best.append(('combine',
                             'SMs %s, NVL chunk %s' % (m.group(1), m.group(2)),
                             float(m.group(3)), float(m.group(5))))
                continue
            m = RE_OP.search(ln)
            if m:
                ops.append(tuple(float(x) for x in m.groups()[1:]))
                continue
            m = RE_DC.search(ln)
            if m:
                dc.append(tuple(float(x) for x in m.groups()[1:]))
                continue
            if RE_ERR.search(ln):
                errs.append(ln.strip()[:200])

    name = path.replace('\\', '/').split('/')[-1]
    print('=== %s ===' % name)

    if best:
        print('  [高吞吐 Normal Best]')
        for op, cfg, bw, t in best:
            print('    %-16s %-28s %10.2f GB/s  %10.2f us' % (op, cfg, bw, t))

    if ops:
        d_bw = (min(x[0] for x in ops), max(x[0] for x in ops))
        d_t = (min(x[1] for x in ops), max(x[1] for x in ops))
        c_bw = (min(x[2] for x in ops), max(x[2] for x in ops))
        c_t = (min(x[3] for x in ops), max(x[3] for x in ops))
        print('  [低延迟 LL 单卡指标 ranks=%d]' % len(ops))
        print('    Dispatch : %.2f ~ %.2f GB/s | %.1f ~ %.1f us' % (d_bw[0], d_bw[1], d_t[0], d_t[1]))
        print('    Combine  : %.2f ~ %.2f GB/s | %.1f ~ %.1f us' % (c_bw[0], c_bw[1], c_t[0], c_t[1]))

    if dc:
        bw = (min(x[0] for x in dc), max(x[0] for x in dc))
        av = (min(x[1] for x in dc), max(x[1] for x in dc))
        print('  [低延迟 Dispatch+Combine 采样=%d]' % len(dc))
        print('    带宽 %.2f ~ %.2f GB/s | 时延 %.1f ~ %.1f us (min_t %.1f, max_t %.1f)' % (
            bw[0], bw[1], av[0], av[1],
            min(x[2] for x in dc), max(x[3] for x in dc)))

    if not (best or ops or dc):
        print('  (未匹配到结果行：确认日志完整、脚本为 test_intranode.py / test_low_latency.py)')

    print('  错误行: %d' % len(errs))
    for e in errs[:5]:
        print('    ' + e)
    print()


if __name__ == '__main__':
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)
    for p in sys.argv[1:]:
        parse(p)
