#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""6.2 性能数据自校验

从 ACB 原始 results_*.json 逐并发档提取指标，并做 7 项一致性校验：
  A completed 与 num_prompts_per_conc 是否相符
  B total_input/output_tokens 是否等于 completed*isl / completed*osl
  C total_token_throughput 是否等于 input+output
  D input_throughput 是否等于 isl/osl * output_throughput
  E median <= p90 <= p99（ttft / tpot / itl 三项）
  F 吞吐随并发单调不减
  G server_metrics.status 是否 partial/ok，采集是否覆盖

输出两文件：
  audit_rows.tsv   逐档明细（含校验列）
  audit_issues.txt 问题清单
"""
import glob
import json
import os
import sys

BASE = os.environ.get("WORK_ROOT", os.getcwd())
PATTERNS = [
    ("official", "outputs/perf/*/results_*.json"),
    ("knee", "outputs/knee/*/results_*.json"),
    ("agentic", "outputs/agentic/*/results_*.json"),
]

FIELDS = [
    "case", "tag", "conc", "completed", "npc", "isl", "osl", "prefix",
    "in_tps", "out_tps", "tot_tps",
    "ttft_p90", "ttft_p99", "ttft_med",
    "tpot_p90", "tpot_p99", "tpot_med",
    "itl_p90", "itl_p99", "itl_med",
    "succ_pct", "peak_tok_usage", "sm_status", "retract_obs", "ck",
]


def gv(g, k, d=None):
    v = g.get(k, d)
    return v


def audit_file(path, tag):
    issues = []
    rows = []
    try:
        d = json.load(open(path))
    except Exception as e:
        return rows, ["[READ_FAIL] %s : %s" % (path, e)]
    bms = [b for b in (d.get("benchmarks") or [])
           if b.get("operator") == "inference_perf"] or (d.get("benchmarks") or [])
    if not bms:
        return rows, ["[NO_BENCH] %s" % path]
    b = bms[0]
    if b.get("status") != "success":
        issues.append("[STATUS] %s status=%s" % (path, b.get("status")))
    cfg = b.get("config") or {}
    npc = cfg.get("num_prompts_per_conc")
    case = os.path.basename(os.path.dirname(path))

    for g in (b.get("performance") or {}).get("groups") or []:
        conc = gv(g, "concurrency")
        comp = gv(g, "completed")
        isl = gv(g, "isl")
        osl = gv(g, "osl")
        in_tps = gv(g, "input_throughput")
        out_tps = gv(g, "output_throughput")
        tot_tps = gv(g, "total_token_throughput")
        tin = gv(g, "total_input_tokens")
        tout = gv(g, "total_output_tokens")
        sm = gv(g, "server_metrics") or {}
        ck = []

        # A. completed 应为 conc*npc（npc 是每个并发槽的条数）
        #    duration 型（agentic）不适用，跳过
        succ = None
        if npc and comp is not None and conc:
            expect = conc * npc
            if comp == expect:
                succ = 100.0
            elif comp < expect and comp > expect * 0.9:
                succ = round(100.0 * comp / expect, 2)
                issues.append("[A-DROP] %s/%s c=%s completed=%s/%s 成功率=%.2f%%"
                              % (case, tag, conc, comp, expect, succ))
            elif tag != "agentic":
                ck.append("A")
                issues.append("[A] %s/%s c=%s completed=%s 与 conc*npc=%s 偏差过大"
                              % (case, tag, conc, comp, expect))

        # B. token totals
        if comp and isl and tin is not None:
            exp = comp * isl
            if abs(tin - exp) > max(1, 0.01 * exp):
                ck.append("B")
                issues.append("[B] %s/%s c=%s total_input_tokens=%s != completed*isl=%s"
                              % (case, tag, conc, tin, exp))
        if comp and osl and tout is not None:
            exp = comp * osl
            if abs(tout - exp) > max(1, 0.01 * exp):
                ck.append("B")
                issues.append("[B] %s/%s c=%s total_output_tokens=%s != completed*osl=%s"
                              % (case, tag, conc, tout, exp))

        # C. total = in + out
        if None not in (tot_tps, in_tps, out_tps):
            if abs(tot_tps - (in_tps + out_tps)) > max(0.5, 0.01 * abs(tot_tps)):
                ck.append("C")
                issues.append("[C] %s/%s c=%s total=%.2f != in+out=%.2f"
                              % (case, tag, conc, tot_tps, in_tps + out_tps))

        # D. in_tps ~ isl/osl * out_tps
        if None not in (in_tps, out_tps, isl, osl) and out_tps:
            exp = out_tps * float(isl) / float(osl)
            if abs(in_tps - exp) > max(1.0, 0.02 * exp):
                ck.append("D")
                issues.append("[D] %s/%s c=%s in_tps=%.2f vs isl/osl*out=%.2f"
                              % (case, tag, conc, in_tps, exp))

        # E. median <= p90 <= p99
        for name in ("ttft", "tpot", "itl"):
            med = gv(g, "%s_med_ms" % name)
            p90 = gv(g, "%s_p90_ms" % name)
            p99 = gv(g, "%s_p99_ms" % name)
            if None in (med, p90, p99):
                continue
            if not (med <= p90 * 1.0001 + 1e-9 and p90 <= p99 * 1.0001 + 1e-9):
                ck.append("E")
                issues.append("[E] %s/%s c=%s %s: med=%.2f p90=%.2f p99=%.2f 次序异常"
                              % (case, tag, conc, name, med, p90, p99))

        # G. server metrics
        st = sm.get("status")
        if st and st not in ("ok", "partial"):
            ck.append("G")
            issues.append("[G] %s/%s c=%s server_metrics.status=%s"
                          % (case, tag, conc, st))

        rows.append({
            "case": case, "tag": tag, "conc": conc, "completed": comp,
            "npc": npc, "isl": isl, "osl": osl, "prefix": gv(g, "prefix"),
            "in_tps": in_tps, "out_tps": out_tps, "tot_tps": tot_tps,
            "ttft_p90": gv(g, "p90_ttft_ms"), "ttft_p99": gv(g, "p99_ttft_ms"),
            "ttft_med": gv(g, "median_ttft_ms"),
            "tpot_p90": gv(g, "p90_tpot_ms"), "tpot_p99": gv(g, "p99_tpot_ms"),
            "tpot_med": gv(g, "median_tpot_ms"),
            "itl_p90": gv(g, "p90_itl_ms"), "itl_p99": gv(g, "p99_itl_ms"),
            "itl_med": gv(g, "median_itl_ms"),
            "succ_pct": succ,
            "peak_tok_usage": gv(g, "peak_token_usage"),
            "sm_status": st,
            "retract_obs": sm.get("retraction_counter_observed"),
            "ck": ",".join(ck),
        })

    # F. monotonicity of throughput vs concurrency
    seq = sorted([r for r in rows if r.get("conc") is not None],
                 key=lambda r: r["conc"])
    for a, b2 in zip(seq, seq[1:]):
        if a["tot_tps"] and b2["tot_tps"] and b2["tot_tps"] < a["tot_tps"] * 0.97:
            issues.append("[F] %s/%s 吞吐下降: c=%s %.1f -> c=%s %.1f (-%.1f%%)"
                          % (case, tag, a["conc"], a["tot_tps"],
                             b2["conc"], b2["tot_tps"],
                             (1 - b2["tot_tps"] / a["tot_tps"]) * 100))
    return rows, issues


def main():
    all_rows = []
    all_issues = []
    for tag, pat in PATTERNS:
        for p in sorted(glob.glob(os.path.join(BASE, pat))):
            r, i = audit_file(p, tag)
            all_rows.extend(r)
            all_issues.extend(i)
            print("scanned %-40s groups=%d issues=%d" % (p.replace(BASE + "/", ""),
                                                         len(r), len(i)))
    os.makedirs(os.path.join(BASE, "logs"), exist_ok=True)
    out_tsv = os.path.join(BASE, "logs/audit_rows.tsv")
    with open(out_tsv, "w") as f:
        f.write("\t".join(FIELDS) + "\n")
        for r in all_rows:
            f.write("\t".join("" if r.get(k) is None else
                              (("%.4f" % r[k]) if isinstance(r[k], float) else str(r[k]))
                              for k in FIELDS) + "\n")
    out_iss = os.path.join(BASE, "logs/audit_issues.txt")
    with open(out_iss, "w") as f:
        f.write("\n".join(all_issues) + ("\n" if all_issues else "NO_ISSUES\n"))
    print("\nrows=%d issues=%d" % (len(all_rows), len(all_issues)))
    print("->", out_tsv)
    print("->", out_iss)


if __name__ == "__main__":
    main()
