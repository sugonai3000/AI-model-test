#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
6.2 性能测试汇总器。

从 acb 的产物里把每档指标捞出来，按方案 6.2.5 的记录表口径汇总，
并给出 SLO 判定、最大并发结论、失败档位与下一步建议。

产物位置（acb 的 raw_workdir 规则）：
    <output_dir>/details/inferencex/performance_<mode>/
        standard_isl1024_osl1024_p0_c4.json         结果
        standard_isl1024_osl1024_p0_c4.json.log     压测工具原生日志（打屏）
        standard_isl1024_osl1024_p0_c4.json.metrics.json  该档监控

用法：
    python3 summarize.py --cases cases.yaml --root outputs/perf [--tag w1]
    # 把拐点细化的补充数据合并进主报告（同 conc 以主 root 为准）
    python3 summarize.py --cases cases.yaml --root outputs/perf \
        --extra-root outputs/knee --tag final
"""

import argparse
import ast
import csv
import json
import os
import re
import sys
from collections import defaultdict

try:
    import yaml
except ImportError:
    sys.exit("需要 pyyaml：python3 -m pip install pyyaml")

# 结果文件名：standard_isl1024_osl1024_p0_c4.json
FNAME_RE = re.compile(r"_isl(\d+)_osl(\d+)_p(\d+)_c(\d+)\.json$")

# acb 打印的压测命令里的请求数/并发对：--num-prompts 10 --max-concurrency 1
NP_RE = re.compile(r"--num-prompts\s+(\d+)\s+--max-concurrency\s+(\d+)")


def pick(d, *names, default=None):
    """按候选名依次取值 —— 兼容不同版本 benchmark_serving 的字段命名。"""
    if not isinstance(d, dict):
        return default
    for n in names:
        if n in d and d[n] is not None:
            return d[n]
    return default


def to_float(v, default=None):
    try:
        if v is None:
            return default
        return float(v)
    except (TypeError, ValueError):
        return default


def parse_metrics_json(path):
    """读 .metrics.json，取 KV cache 三项（方案 6.1.2）。"""
    out = {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            d = json.load(f)
    except Exception:
        return out
    if not isinstance(d, dict):
        return out
    out["token_usage"] = to_float(pick(d, "token_usage", "gpu_cache_usage_perc",
                                       "kv_cache_usage", "cache_usage"))
    out["cache_hit_rate"] = to_float(pick(d, "cache_hit_rate", "gpu_prefix_cache_hit_rate",
                                          "prefix_cache_hit_rate", "hit_rate"))
    out["num_retracted_reqs"] = to_float(pick(d, "num_retracted_reqs", "retracted_reqs",
                                              "num_preemptions"))
    return out


def scan_case(case_dir):
    """扫一个用例目录，返回该用例下每档的记录列表。"""
    recs = []
    detail_root = os.path.join(case_dir, "details", "inferencex")
    if not os.path.isdir(detail_root):
        return recs

    for sub in sorted(os.listdir(detail_root)):
        wdir = os.path.join(detail_root, sub)
        if not os.path.isdir(wdir):
            continue
        mode = sub.split("_", 1)[1] if "_" in sub else sub

        for fn in sorted(os.listdir(wdir)):
            if not fn.endswith(".json"):
                continue
            # 排除监控/汇总类，只留结果 JSON
            if fn.endswith(".metrics.json") or fn == "server_metrics.json":
                continue
            m = FNAME_RE.search(fn)
            if not m:
                continue

            path = os.path.join(wdir, fn)
            try:
                with open(path, "r", encoding="utf-8") as f:
                    d = json.load(f)
            except Exception as e:
                recs.append({
                    "mode": mode, "file": fn, "parse_error": str(e),
                    "isl": int(m.group(1)), "osl": int(m.group(2)),
                    "prefix": int(m.group(3)), "conc": int(m.group(4)),
                })
                continue
            if not isinstance(d, dict):
                continue

            isl, osl, pfx, conc = (int(m.group(i)) for i in (1, 2, 3, 4))

            rec = {
                "mode": mode,
                "file": fn,
                "isl": isl, "osl": osl, "prefix": pfx, "conc": conc,
                # 吞吐（方案 6.2.5：输入/输出/总）
                "input_throughput": to_float(pick(d, "input_throughput", "request_throughput")),
                "output_throughput": to_float(pick(d, "output_throughput")),
                "total_throughput": to_float(pick(d, "total_token_throughput", "total_throughput")),
                "total_input_tokens": to_float(pick(d, "total_input_tokens")),
                "total_output_tokens": to_float(pick(d, "total_output_tokens")),
                # 延迟三件套：P90 / P99 / Median
                "ttft_p90": to_float(pick(d, "p90_ttft_ms", "p90_ttft")),
                "ttft_p99": to_float(pick(d, "p99_ttft_ms", "p99_ttft")),
                "ttft_med": to_float(pick(d, "median_ttft_ms", "median_ttft")),
                "tpot_p90": to_float(pick(d, "p90_tpot_ms", "p90_tpot")),
                "tpot_p99": to_float(pick(d, "p99_tpot_ms", "p99_tpot")),
                "tpot_med": to_float(pick(d, "median_tpot_ms", "median_tpot")),
                "itl_p90": to_float(pick(d, "p90_itl_ms", "p90_itl")),
                "itl_p99": to_float(pick(d, "p99_itl_ms", "p99_itl")),
                "itl_med": to_float(pick(d, "median_itl_ms", "median_itl")),
                "e2el_med": to_float(pick(d, "median_e2el_ms")),
            }

            # 成功率：优先用请求计数，拿不到就当 100%（并标注）
            completed = to_float(pick(d, "completed", "successful_requests", "num_completed"))
            total = to_float(pick(d, "num_prompts", "total_requests", "request_count"))
            if completed is not None and total and total > 0:
                rec["success_rate"] = completed / total * 100.0
                rec["completed"], rec["requested"] = int(completed), int(total)
            else:
                rec["success_rate"] = None

            # KV cache（从同名 .metrics.json 取）
            mj = os.path.join(wdir, fn[:-5] + ".metrics.json")
            rec.update(parse_metrics_json(mj) if os.path.isfile(mj) else {})

            recs.append(rec)
    return recs


def _np_from_log(case_dir):
    """从 acb.log 的 `--num-prompts N --max-concurrency C` 提取 并发->请求数 映射。

    成功率的"应有请求数"只在这条命令行里，结果 JSON 的 group 只有 completed。
    """
    np_by_conc = {}
    log = os.path.join(case_dir, "acb.log")
    if not os.path.isfile(log):
        return np_by_conc
    with open(log, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            m = NP_RE.search(line)
            if m:
                np_by_conc[int(m.group(2))] = int(m.group(1))
    return np_by_conc


def _kv_from_group(g):
    """把 group 里的 KV cache 观测映射成统一字段。

    acb 的 ``server_metrics.summary()`` 把 KV 观测平铺到 group 上：
      - ``peak_token_usage`` / ``mean_token_usage``（time_weighted_max_across_series）
      - ``cache_hit_rate``（仅当 counter 校验通过时才给）
      - ``num_retracted_reqs``（仅当引擎暴露了 retractions counter 才有）
      - ``server_metrics.status``：available / partial / unavailable
    """
    sm = g.get("server_metrics") if isinstance(g.get("server_metrics"), dict) else {}
    out = {}
    tu = to_float(g.get("peak_token_usage"))
    if tu is None:
        tu = to_float(pick(g, "token_usage", "kv_cache_usage", default=None))
    if tu is not None:
        out["token_usage"] = tu
    chr_ = to_float(g.get("cache_hit_rate"))
    if chr_ is None:
        chr_ = to_float(pick(g, "prefix_cache_hit_rate", "hit_rate", default=None))
    if chr_ is not None:
        out["cache_hit_rate"] = chr_
    nr = to_float(pick(g, "num_retracted_reqs", "retracted_reqs", default=None))
    if nr is None:
        nr = to_float(sm.get("num_retracted_reqs"))
    if nr is not None:
        out["num_retracted_reqs"] = nr
    if g.get("kv_metrics_available") or sm.get("samples"):
        out["kv_available"] = True
    if sm.get("status"):
        out["kv_status"] = sm.get("status")
    return out


def scan_acb_result(case_dir, mode="standard"):
    """首选取数：acb 标准结果 JSON（``results_*.json``）。

    结构为 ``benchmarks[*].performance.groups[]``，每档一个 dict，
    除吞吐/延迟百分位外还带 KV cache 观测。同一用例重复跑会生成多个
    带时间戳的文件，只取最新一个。
    """
    files = sorted(
        [f for f in os.listdir(case_dir) if f.startswith("results_") and f.endswith(".json")],
        key=lambda f: os.path.getmtime(os.path.join(case_dir, f)),
    ) if os.path.isdir(case_dir) else []
    if not files:
        return []

    np_by_conc = _np_from_log(case_dir)
    recs = []
    with open(os.path.join(case_dir, files[-1]), "r", encoding="utf-8") as f:
        doc = json.load(f)

    for bench in doc.get("benchmarks") or []:
        perf = bench.get("performance") if isinstance(bench, dict) else None
        if not isinstance(perf, dict):
            continue
        for g in perf.get("groups") or []:
            if not isinstance(g, dict) or g.get("status") == "failed":
                continue
            conc = int(g.get("concurrency", 0) or 0)
            rec = {
                "mode": mode,
                "file": files[-1],
                "isl": int(g.get("isl", 0) or 0),
                "osl": int(g.get("osl", 0) or 0),
                "prefix": int(g.get("prefix", 0) or 0),
                "conc": conc,
                "input_throughput": to_float(g.get("input_throughput")),
                "output_throughput": to_float(g.get("output_throughput")),
                "total_throughput": to_float(g.get("total_token_throughput")),
                "total_input_tokens": to_float(g.get("total_input_tokens")),
                "total_output_tokens": to_float(g.get("total_output_tokens")),
                "ttft_p90": to_float(pick(g, "p90_ttft_ms", "p90_ttft")),
                "ttft_p99": to_float(pick(g, "p99_ttft_ms", "p99_ttft")),
                "ttft_med": to_float(pick(g, "median_ttft_ms", "median_ttft")),
                "tpot_p90": to_float(pick(g, "p90_tpot_ms", "p90_tpot")),
                "tpot_p99": to_float(pick(g, "p99_tpot_ms", "p99_tpot")),
                "tpot_med": to_float(pick(g, "median_tpot_ms", "median_tpot")),
                "itl_p90": to_float(pick(g, "p90_itl_ms", "p90_itl")),
                "itl_p99": to_float(pick(g, "p99_itl_ms", "p99_itl")),
                "itl_med": to_float(pick(g, "median_itl_ms", "median_itl")),
                "e2el_med": to_float(pick(g, "median_e2el_ms")),
            }
            completed = to_float(g.get("completed"))
            requested = np_by_conc.get(conc)
            if completed is not None and requested:
                rec["success_rate"] = completed / requested * 100.0
                rec["completed"], rec["requested"] = int(completed), int(requested)
            else:
                rec["success_rate"] = None
            rec.update(_kv_from_group(g))
            recs.append(rec)
    return recs


def scan_acb_log(case_dir, mode="standard"):
    """兜底取数：从 acb.log 里的 ``groups: [...]`` 还原每档指标。

    为什么需要这条路径
    ------------------
    acb 的 ResultCollector 在采集阶段会调 ``plugin.detect_devices()``，
    在国产加速卡（DCU）环境下会抛 ``No CUDA GPUs are available``，
    于是结果从未落盘——日志里只剩两行 ``No results to save``。
    但指标本身在失败**之前**已经完整打印到日志了::

        [ts][exec_cmd.py:1265][INFO]   groups: [{'isl': 1024, ...}, ...]

    这段是标准 Python 字面量（dict/list/数字/布尔），用 ast.literal_eval
    还原比正则抠数字可靠得多，也不受浮点格式影响。

    同一用例重复跑时 acb.log 是追加的，所以只取**最后一段** groups。
    """
    log = os.path.join(case_dir, "acb.log")
    if not os.path.isfile(log):
        return []

    groups = None
    # conc -> num_prompts，用于算成功率分母（--num-prompts N --max-concurrency C）
    np_by_conc = {}

    with open(log, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            m = NP_RE.search(line)
            if m:
                np_by_conc[int(m.group(2))] = int(m.group(1))
            if "groups: [" in line:
                idx = line.find("groups: ")
                try:
                    val = ast.literal_eval(line[idx + len("groups: "):].strip())
                except (ValueError, SyntaxError):
                    continue
                if isinstance(val, list):
                    groups = val  # 覆盖：永远保留最后一段

    recs = []
    for g in groups or []:
        if not isinstance(g, dict):
            continue
        conc = int(g.get("concurrency", 0) or 0)
        sm = g.get("server_metrics") or {}

        rec = {
            "mode": mode,
            "file": "acb.log:groups",
            "isl": int(g.get("isl", 0) or 0),
            "osl": int(g.get("osl", 0) or 0),
            "prefix": int(g.get("prefix", 0) or 0),
            "conc": conc,
            "input_throughput": to_float(g.get("input_throughput")),
            "output_throughput": to_float(g.get("output_throughput")),
            "total_throughput": to_float(g.get("total_token_throughput")),
            "total_input_tokens": to_float(g.get("total_input_tokens")),
            "total_output_tokens": to_float(g.get("total_output_tokens")),
            "ttft_p90": to_float(pick(g, "p90_ttft_ms", "p90_ttft")),
            "ttft_p99": to_float(pick(g, "p99_ttft_ms", "p99_ttft")),
            "ttft_med": to_float(pick(g, "median_ttft_ms", "median_ttft")),
            "tpot_p90": to_float(pick(g, "p90_tpot_ms", "p90_tpot")),
            "tpot_p99": to_float(pick(g, "p99_tpot_ms", "p99_tpot")),
            "tpot_med": to_float(pick(g, "median_tpot_ms", "median_tpot")),
            "itl_p90": to_float(pick(g, "p90_itl_ms", "p90_itl")),
            "itl_p99": to_float(pick(g, "p99_itl_ms", "p99_itl")),
            "itl_med": to_float(pick(g, "median_itl_ms", "median_itl")),
            "e2el_med": to_float(pick(g, "median_e2el_ms")),
        }

        completed = to_float(g.get("completed"))
        requested = np_by_conc.get(conc)
        if completed is not None and requested:
            rec["success_rate"] = completed / requested * 100.0
            rec["completed"], rec["requested"] = int(completed), int(requested)
        else:
            rec["success_rate"] = None

        # KV cache：优先看 group 自带的 server_metrics 段
        rec.update(_kv_from_group(g))

        recs.append(rec)
    return recs


def judge(rec, case):
    """按 SLO 判定单档。返回 (verdict, reasons)。"""
    reasons = []
    if rec.get("parse_error"):
        return "ERROR", ["结果 JSON 解析失败"]
    if rec.get("ttft_p90") is None:
        return "ERROR", ["缺少 TTFT 数据（该档可能失败）"]

    ok = True
    ttft_limit = case.get("ttft_p90_ms")
    tpot_limit = case.get("tpot_p90_ms")

    if ttft_limit and rec["ttft_p90"] is not None:
        if rec["ttft_p90"] > ttft_limit:
            ok = False
            reasons.append("TTFT p90 %.0fms > %dms" % (rec["ttft_p90"], ttft_limit))
    if tpot_limit and rec.get("tpot_p90") is not None:
        if rec["tpot_p90"] > tpot_limit:
            ok = False
            reasons.append("TPOT p90 %.1fms > %dms" % (rec["tpot_p90"], tpot_limit))

    sr = rec.get("success_rate")
    if sr is not None and sr < 100.0:
        ok = False
        reasons.append("成功率 %.2f%% < 100%%" % sr)

    return ("PASS" if ok else "FAIL"), reasons


def fmt(v, nd=1, suffix=""):
    if v is None:
        return "-"
    if nd == 0:
        return "%d%s" % (v, suffix)
    return ("%." + str(nd) + "f%s") % (v, suffix)


def _load_case_recs(cdir, mode):
    """按优先级取一个用例目录下的各档数据，返回 (recs, 数据来源说明)。

    优先级：ACB 标准结果 JSON → 逐档产物 JSON → acb.log 兜底。
    """
    recs = scan_acb_result(cdir, mode)
    if recs:
        return recs, "ACB 结果 JSON"
    recs = scan_case(cdir)
    if recs:
        return recs, "产物 JSON"
    # 标准产物缺失（acb 因设备采集失败没落盘）→ 退回解析 acb.log
    return scan_acb_log(cdir, mode), "acb.log 兜底"


def build_report(doc, root, tag, per_case):
    target = doc["target"]
    cases = {c["id"]: c for c in doc["cases"]}
    L = []
    A = L.append

    A("# 6.2 在线推理性能测试结果")
    A("")
    A("- 运行标签：`%s`" % tag)
    A("- 服务地址：`%s`" % target["api_url"])
    A("- 模型：`%s`" % target["model"])
    A("- 产物根目录：`%s`" % root)
    A("")

    # ── 结论总览 ──
    A("## 一、结论总览")
    A("")
    A("| 用例 | 场景 | ISL/OSL | SLO(TTFT/TPOT) | 最大并发 | 首破档 | 该档 p90 TTFT | p90 TPOT | 判定 |")
    A("|---|---|---|---|---|---|---|---|---|")

    summary_rows = []
    for cid, c in cases.items():
        recs = per_case.get(cid, [])
        slo = "%.0fs / %dms" % ((c.get("ttft_p90_ms") or 0) / 1000.0, c.get("tpot_p90_ms") or 0)
        if not recs:
            A("| %s | %s | - | %s | - | - | - | - | **未执行** |" % (cid, c.get("title", ""), slo))
            summary_rows.append((cid, c, [], None, "未执行"))
            continue

        passed = [r for r in recs if r["verdict"] == "PASS"]
        if passed:
            best = max(passed, key=lambda r: r["conc"])
            verdict = "**通过**"
        else:
            best = None
            verdict = "**未达标**"

        fails_ = sorted([r for r in recs if r["verdict"] != "PASS" and r.get("conc")], key=lambda r: r["conc"])
        first_break = str(fails_[0]["conc"]) if fails_ else "-"

        isl_txt = "/".join(str(x) for x in (c.get("isl") or [])) or "trace"
        A("| %s | %s | %s/%s | %s | %s | %s | %s | %s | %s |" % (
            cid, c.get("title", ""), isl_txt, c.get("osl", "-"), slo,
            best["conc"] if best else "-", first_break,
            fmt(best["ttft_p90"], 0, "ms") if best else "-",
            fmt(best["tpot_p90"], 1, "ms") if best else "-",
            verdict))
        summary_rows.append((cid, c, recs, best, verdict))

    A("")

    # ── 逐用例明细 ──
    A("## 二、逐档明细")
    A("")
    for cid, c, recs, best, verdict in summary_rows:
        A("### %s  %s" % (cid, c.get("title", "")))
        A("")
        if not recs:
            A("_无产物，未执行或全部失败。_")
            A("")
            continue

        A("| CONC | 输入吞吐 | 输出吞吐 | 总吞吐 | TTFT P90 | TTFT P99 | TTFT Med | TPOT P90 | TPOT P99 | TPOT Med | ITL P90 | 成功率 | 判定 |")
        A("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
        for r in sorted(recs, key=lambda x: x["conc"]):
            sr = "100%" if r.get("success_rate") is None else fmt(r["success_rate"], 2, "%")
            note = r["verdict"]
            if r.get("reasons"):
                note += " <br><sub>%s</sub>" % "；".join(r["reasons"])
            A("| %d | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
                r["conc"],
                fmt(r.get("input_throughput"), 2),
                fmt(r.get("output_throughput"), 2),
                fmt(r.get("total_throughput"), 2),
                fmt(r.get("ttft_p90"), 0, "ms"),
                fmt(r.get("ttft_p99"), 0, "ms"),
                fmt(r.get("ttft_med"), 0, "ms"),
                fmt(r.get("tpot_p90"), 1, "ms"),
                fmt(r.get("tpot_p99"), 1, "ms"),
                fmt(r.get("tpot_med"), 1, "ms"),
                fmt(r.get("itl_p90"), 1, "ms"),
                sr, note))
        A("")

        # KV cache
        kv = [r for r in recs if r.get("token_usage") is not None or r.get("cache_hit_rate") is not None]
        if kv:
            A("**KV cache（方案 6.1.2 三项，峰值水位）**")
            A("")
            A("| CONC | token_usage | cache_hit_rate | num_retracted_reqs |")
            A("|---|---|---|---|")
            for r in sorted(kv, key=lambda x: x["conc"]):
                tu = r.get("token_usage")
                ch = r.get("cache_hit_rate")
                A("| %d | %s | %s | %s |" % (
                    r["conc"],
                    fmt(tu * 100.0, 1, "%") if tu is not None else "-",
                    fmt(ch * 100.0, 1, "%") if ch is not None else "未暴露",
                    fmt(r.get("num_retracted_reqs"), 0) if r.get("num_retracted_reqs") is not None else "0（未抢占）"))
            A("")
            status = sorted({r.get("kv_status") for r in kv if r.get("kv_status")})
            if status:
                A("<sub>采集状态：%s。cache_hit_rate 仅在引擎 cache_hits/queries 计数器校验通过时给出；"
                  "num_retracted_reqs 在零抢占时引擎不暴露该计数器（视为正常）。</sub>"
                  % "、".join(status))
                A("")

        # 失败档位与细化建议
        fails = [r for r in recs if r["verdict"] != "PASS"]
        if fails:
            cand = [f for f in fails if f.get("conc")]
            cand.sort(key=lambda r: r["conc"])
            first_fail = cand[0]
            prev = [r["conc"] for r in recs if r["verdict"] == "PASS" and r["conc"] < first_fail["conc"]]
            A("> **首个不达标档位：CONC=%d**（%s）" % (first_fail["conc"], "；".join(first_fail.get("reasons") or ["无数据"])))
            if prev:
                lo = max(prev)
                gap = first_fail["conc"] - lo
                # 方案只要求「按 10 为单位」探索；区间已小于该粒度就直接判收敛
                if gap <= 10:
                    A("> **拐点已收敛**：CONC=%d 通过、CONC=%d 不达标，相邻步长 %d，"
                      "已达方案要求的探索粒度（可视为 SLO 边界）。" % (lo, first_fail["conc"], gap))
                else:
                    pts = sorted({lo + max(1, int(round(gap * k / 4.0))) for k in (1, 2, 3)})
                    pts = [p for p in pts if lo < p < first_fail["conc"]]
                    A("> 方案要求在该档位附近细化探索，建议补测：%s"
                      "（在 CONC=%d 通过、CONC=%d 不达标之间定位拐点）"
                      % (", ".join(str(p) for p in pts), lo, first_fail["conc"]))
            A("")

    # ── 异常 ──
    A("## 三、异常与缺失")
    A("")
    any_issue = False
    for cid, c, recs, best, verdict in summary_rows:
        if verdict == "未执行":
            A("- `%s` 未产生任何产物" % cid)
            any_issue = True
        errs = [r for r in recs if r["verdict"] == "ERROR"]
        if errs:
            A("- `%s` 有 %d 档结果缺失或解析失败：%s" % (
                cid, len(errs), ", ".join("c%d" % e["conc"] for e in errs)))
            any_issue = True
    if not any_issue:
        A("- 无异常，全部档位均有有效数据。")
    A("")

    # ── 下一步 ──
    A("## 四、下一步")
    A("")
    A("1. 用例上表的「最大并发」即为 6.3 长稳测试的并发取值依据（方案要求取符合 SLO 且 ISL/OSL 最长的组合）。")
    A("2. 若某用例仍标注「建议补测」，按提示点位补跑后，用 `--extra-root` 合并进本报告即可。")
    A("3. 原始打屏日志在 `logs/`，每档压测工具原生日志在 `outputs/perf/<case>/details/inferencex/*/*.json.log`。")
    A("")
    return "\n".join(L)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cases", default="cases.yaml")
    ap.add_argument("--root", required=True, help="outputs/perf 根目录")
    ap.add_argument("--extra-root", action="append", default=None,
                    help="补充数据根目录（如拐点细化 outputs/knee），可重复传多次或逗号分隔；"
                         "同名用例按 conc 合并，同一 conc 以 --root 为准")
    ap.add_argument("--tag", default="", help="运行标签，用于报告命名")
    ap.add_argument("--out", default=None, help="报告输出目录（默认 = root 的上一层）")
    args = ap.parse_args()

    with open(args.cases, "r", encoding="utf-8") as f:
        doc = yaml.safe_load(f)

    per_case = defaultdict(list)
    extra_roots = []
    for r in (args.extra_root or []):
        extra_roots.extend([p for p in str(r).split(",") if p.strip()])

    for c in doc["cases"]:
        mode = c.get("perf_mode", "standard")
        cdir = os.path.join(args.root, c["id"])
        recs, src = _load_case_recs(cdir, mode)

        n_extra = 0
        for eroot in extra_roots:
            edir = os.path.join(eroot, c["id"])
            if not os.path.isdir(edir):
                continue
            erecs, esrc = _load_case_recs(edir, mode)
            if not erecs:
                continue
            have = {r["conc"] for r in recs}
            add = [r for r in erecs if r["conc"] not in have]
            if add:
                n_extra += len(add)
                src += " + %d 档补充(%s)" % (len(add), esrc)
                recs = recs + add

        for r in recs:
            v, reasons = judge(r, c)
            r["verdict"], r["reasons"] = v, reasons
        per_case[c["id"]] = recs
        print("[scan] %-12s %d 档  (%s)" % (c["id"], len(recs), src))

    outdir = args.out or os.path.dirname(os.path.abspath(args.root.rstrip("/")))
    os.makedirs(outdir, exist_ok=True)
    suffix = ("_" + args.tag) if args.tag else ""

    # Markdown
    md = build_report(doc, args.root, args.tag or "-", per_case)
    md_path = os.path.join(outdir, "report%s.md" % suffix)
    with open(md_path, "w", encoding="utf-8") as f:
        f.write(md)
    print("[out] %s" % md_path)

    # CSV（方案 6.2.5 记录表）
    csv_path = os.path.join(outdir, "summary%s.csv" % suffix)
    cols = ["case", "title", "isl", "osl", "prefix", "conc",
            "input_throughput", "output_throughput", "total_throughput",
            "ttft_p90_ms", "ttft_p99_ms", "ttft_med_ms",
            "tpot_p90_ms", "tpot_p99_ms", "tpot_med_ms",
            "itl_p90_ms", "itl_p99_ms", "itl_med_ms",
            "success_rate", "token_usage", "cache_hit_rate", "num_retracted_reqs",
            "verdict", "reason"]
    with open(csv_path, "w", encoding="utf-8-sig", newline="") as f:
        w = csv.writer(f)
        w.writerow(cols)
        for c in doc["cases"]:
            for r in sorted(per_case.get(c["id"], []), key=lambda x: x["conc"]):
                w.writerow([
                    c["id"], c.get("title", ""),
                    r.get("isl"), r.get("osl"), r.get("prefix"), r.get("conc"),
                    r.get("input_throughput"), r.get("output_throughput"), r.get("total_throughput"),
                    r.get("ttft_p90"), r.get("ttft_p99"), r.get("ttft_med"),
                    r.get("tpot_p90"), r.get("tpot_p99"), r.get("tpot_med"),
                    r.get("itl_p90"), r.get("itl_p99"), r.get("itl_med"),
                    r.get("success_rate"), r.get("token_usage"), r.get("cache_hit_rate"),
                    r.get("num_retracted_reqs"), r.get("verdict"),
                    "；".join(r.get("reasons") or []),
                ])
    print("[out] %s" % csv_path)

    # JSON（给后续 6.3 / 自动化用）
    json_path = os.path.join(outdir, "summary%s.json" % suffix)
    with open(json_path, "w", encoding="utf-8") as f:
        json.dump({cid: recs for cid, recs in per_case.items()}, f,
                  ensure_ascii=False, indent=2, default=str)
    print("[out] %s" % json_path)


if __name__ == "__main__":
    main()
