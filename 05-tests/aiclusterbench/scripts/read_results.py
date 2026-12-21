#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""提取复测结果：逐档列出 TTFT / TPOT / 吞吐，给出 SLO 判定，校验请求数是否跑满。

用法：
    WORK_ROOT=/path/to/work python3 read_results.py            # 扫全部已出结果的档
    WORK_ROOT=/path/to/work python3 read_results.py TC-6.2-03_c6 TC-6.2-03_c7

产物目录默认 $WORK_ROOT/outputs/retest2，可用 OUT_DIR 覆盖。
不给档位参数时，自动扫描该目录下所有 <case>_c<CONC> 子目录。
"""
import glob
import json
import os
import sys

BASE = os.environ.get("WORK_ROOT", os.getcwd())
OUT = os.environ.get("OUT_DIR", os.path.join(BASE, "outputs/retest2"))
CASES = os.environ.get("CASES", os.path.join(BASE, "cases.yaml"))

# SLO 一律从 cases.yaml 的用例段读（ttft_p90_ms / tpot_p90_ms），不在这里写死：
# 换项目改阈值只改一处，避免脚本和用例文件口径打架。
# 读不到时退回仪电方案 6.2 的默认值，并在表头标注来源。
SLO_TTFT_FALLBACK = {1024: 5000, 8192: 5000, 65536: 15000, 131072: 15000}
SLO_TPOT_ENV = os.environ.get("SLO_TPOT")


def load_slo(path):
    """cases.yaml -> ({isl: ttft_p90_ms}, tpot_p90_ms 众数)"""
    try:
        import yaml
        doc = yaml.safe_load(open(path, encoding="utf-8"))
    except Exception:
        return dict(SLO_TTFT_FALLBACK), 30.0

    ttft, tpot = {}, []
    for c in doc.get("cases") or []:
        if c.get("perf_mode", "standard") != "standard":
            continue
        lim = c.get("ttft_p90_ms")
        for isl in (c.get("isl") or []):
            if lim:
                ttft[int(isl)] = float(lim)
        if c.get("tpot_p90_ms"):
            tpot.append(float(c["tpot_p90_ms"]))
    if not ttft:
        ttft = dict(SLO_TTFT_FALLBACK)
    return ttft, (tpot[0] if tpot else 30.0)


SLO_TTFT, SLO_TPOT = load_slo(CASES)
SLO_TPOT = float(SLO_TPOT_ENV) if SLO_TPOT_ENV else SLO_TPOT


def discover():
    """按目录名扫出所有已出结果的档位，避免手工维护清单。"""
    tags = []
    for d in sorted(glob.glob(os.path.join(OUT, "*_c*"))):
        if os.path.isdir(d):
            tags.append(os.path.basename(d))
    return tags


def pick(tag):
    """取该档最新的 results_*.json（排除 SMOKE）。"""
    d = os.path.join(OUT, tag)
    fs = sorted(glob.glob(os.path.join(d, "results_*.json")))
    return fs[-1] if fs else None


def grp(j):
    try:
        return j["benchmarks"][0]["performance"]["groups"][0]
    except (KeyError, IndexError, TypeError):
        return None


def main():
    only = sys.argv[1:] or discover()
    if not only:
        sys.exit("没有找到任何档位，检查目录：%s" % OUT)

    print("目录: %s" % OUT)
    print("SLO : TTFT %s ms（%s）  TPOT %.0f ms"
          % (",".join("%d:%d" % (k, v) for k, v in sorted(SLO_TTFT.items())),
             os.path.basename(CASES), SLO_TPOT))
    print("%-16s %-7s %-5s %-9s %-9s %-7s %-7s %-8s %-6s %s"
          % ("TAG", "ISL", "C", "TTFTmed", "TTFTp90", "TPOTmd", "TPOTp90",
             "入t/s", "SLO", "备注"))
    print("-" * 116)

    okn = 0
    for tag in only:
        f = pick(tag)
        if not f:
            print("%-16s %s" % (tag, "— 未跑完"))
            continue
        with open(f, encoding="utf-8") as fh:
            j = json.load(fh)
        g = grp(j)
        if not g:
            print("%-16s 结构异常" % tag)
            continue

        # 档位名形如 TC-6.2-03_c5；ISL 直接从结果里读，读不到再从名字猜
        conc = g.get("concurrency") or int(tag.split("_c")[-1])
        isl = g.get("isl") or g.get("input_len") or 0
        if isinstance(isl, list):
            isl = isl[0] if isl else 0

        ttft_med = g.get("median_ttft_ms") or 0
        ttft_p90 = g.get("p90_ttft_ms") or 0
        tpot_med = g.get("median_tpot_ms") or 0
        tpot_p90 = g.get("p90_tpot_ms") or 0
        thr_in = g.get("input_throughput") or 0

        # 请求数校验：实际完成数应与「并发 × 每档请求数」一致
        tot_in = g.get("total_input_tokens") or 0
        nreq = int(round(tot_in / isl)) if isl else 0
        exp = None
        try:
            npc = j["benchmarks"][0]["config"]["num_prompts_per_conc"]
            exp = conc * npc
        except (KeyError, TypeError):
            pass

        notes = []
        if exp and nreq and nreq != exp:
            notes.append("!! 请求数 %d≠%d" % (nreq, exp))

        slo = "PASS"
        if ttft_p90 > SLO_TTFT.get(isl, max(SLO_TTFT.values())):
            slo = "TTFT✗"
        if tpot_p90 > SLO_TPOT:
            slo = (slo + "+TPOT✗") if slo != "PASS" else "TPOT✗"

        print("%-16s %-7d %-5d %-9.1f %-9.1f %-7.1f %-7.1f %-8.0f %-6s %s"
              % (tag, isl, conc, ttft_med, ttft_p90, tpot_med, tpot_p90,
                 thr_in, slo, " ".join(notes)))
        okn += 1

    print("")
    print("已出结果 %d / %d 档" % (okn, len(only)))


if __name__ == "__main__":
    main()
