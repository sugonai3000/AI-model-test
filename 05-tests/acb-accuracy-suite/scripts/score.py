#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""统一取分：GSM8K / MMLU-Pro 走 evalscope 口径，DeepSWE 走 reward.json 口径。

三个数据集的"分数在哪里"完全不同，取错地方就会得到假数：
  · GSM8K    → ACB 结果 JSON 的 benchmarks[0].performance.accuracy
  · MMLU-Pro → evalscope 报告 reports/<model>/mmlu_pro.json 的 score
               （ACB 层那份 results_*.json 常常是 status=failed、没有 performance）
  · DeepSWE  → 逐题 verifier/reward.json（汇总成 summary.csv），ACB 面板的 passed 不可信

用法：
    python3 score.py --run outputs/acc/ACC-01
    python3 score.py --run mmlu-pro/results --dataset mmlu_pro
    python3 score.py --run runs/ds113_c2 --dataset deep_swe
    python3 score.py --all --root D:/xxx/GLM5.3精度测试与日志 --json out.json

退出码：0 正常；1 结果缺失或存在需重跑的题；2 参数/路径错误。
"""
import argparse
import csv
import glob
import json
import os
import sys


# ───────────────────────────── 工具 ─────────────────────────────
def newest(paths):
    return max(paths, key=lambda p: os.path.getmtime(p)) if paths else None


def find_all(root, pattern):
    return glob.glob(os.path.join(root, "**", pattern), recursive=True)


def scan_acb_json(root):
    """ACB 层结果 JSON：results_*.json，且带 benchmarks 段。"""
    out = []
    for p in find_all(root, "results_*.json"):
        try:
            with open(p, encoding="utf-8") as f:
                d = json.load(f)
        except Exception:
            continue
        if isinstance(d, dict) and d.get("benchmarks"):
            out.append((os.path.getmtime(p), p, d))
    return sorted(out, key=lambda x: -x[0])


def scan_evalscope(root):
    """evalscope 报告：reports/<model>/<dataset>.json。"""
    out = []
    for p in find_all(root, "*.json"):
        if os.sep + "reports" + os.sep not in p:
            continue
        try:
            with open(p, encoding="utf-8") as f:
                d = json.load(f)
        except Exception:
            continue
        if isinstance(d, dict) and "score" in d and "dataset_name" in d:
            out.append((os.path.getmtime(p), p, d))
    return sorted(out, key=lambda x: -x[0])


def scan_deepswe(root):
    """逐题 reward.json（每个题目取最新一次 trial）。"""
    tasks = {}
    for p in find_all(root, os.path.join("verifier", "reward.json")):
        parts = p.replace("\\", "/").split("/")
        # .../details/deep_swe/<task>/jobs/<ts>/verifier/reward.json
        try:
            i = parts.index("deep_swe")
            task = parts[i + 1]
        except (ValueError, IndexError):
            task = os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(p))))
        mtime = os.path.getmtime(p)
        if task not in tasks or mtime > tasks[task][0]:
            try:
                with open(p, encoding="utf-8") as f:
                    tasks[task] = (mtime, p, json.load(f))
            except Exception:
                tasks[task] = (mtime, p, {})
    return tasks


# ───────────────────────────── 判定 ─────────────────────────────
def classify(rec, patch_bytes, exc_text=""):
    """把「运行期故障」和「模型答不出」分开——故障必须重跑，不能算模型分。"""
    if rec.get("apply_failed"):
        return "APPLY_FAILED"
    if exc_text and "NonZeroAgentExitCodeError" in exc_text:
        return "AGENT_KILLED" if "137" in exc_text else "AGENT_ERROR"
    if rec.get("p2p_total", 0) > 0 and rec.get("p2p_passed", 0) == 0:
        return "P2P_ALL_FAIL"
    if patch_bytes == 0:
        return "EMPTY_PATCH"
    return ""


def report_gsm8k(root):
    cands = scan_acb_json(root)
    if not cands:
        return None, "找不到 ACB 结果 JSON（results_*.json）", 1
    bad = [c for c in cands if not (c[2].get("benchmarks") or [{}])[0].get("performance")]
    for _, p, d in cands:
        b = (d.get("benchmarks") or [{}])[0]
        perf = b.get("performance")
        if perf:
            lines = [
                "  分数 : %.2f%%  (%.4f)" % (perf.get("accuracy_pct", perf.get("accuracy", 0) * 100), perf.get("accuracy", 0)),
                "  样本 : %s" % perf.get("num_samples", "?"),
            ]
            if perf.get("ci99_lower") is not None:
                lines.append("  CI99 : %.2f%% ~ %.2f%%" % (perf["ci99_lower"] * 100, perf["ci99_upper"] * 100))
            lines.append("  状态 : %s   耗时 %.0f s" % (b.get("status"), b.get("duration") or 0))
            lines.append("  来源 : %s" % p)
            if bad:
                lines.append("  注意 : 同目录还有 %d 份失败 JSON（无 performance），已跳过" % len(bad))
            return "\n".join(lines), None, 0
    return None, "ACB 结果 JSON 全部没有 performance 字段（运行失败）\n  参考: %s" % bad[0][1], 1


def report_mmlu(root):
    ev = scan_evalscope(root)
    mmlu = [c for c in ev if "mmlu" in str(c[2].get("dataset_name", "")).lower()]
    pick = mmlu or ev
    if not pick:
        return None, "找不到 evalscope 报告（reports/<model>/*.json）", 1
    _, p, d = pick[0]
    score = d.get("score")
    lines = [
        "  分数 : %.2f%%  (%.4f)" % ((score or 0) * 100, score or 0),
        "  样本 : %s" % d.get("num", "?"),
        "  数据集: %s   模型: %s" % (d.get("dataset_name"), d.get("model_name")),
        "  来源 : %s" % p,
    ]
    acb = scan_acb_json(root)
    if acb:
        ok = [c for c in acb if (c[2].get("benchmarks") or [{}])[0].get("performance")]
        if not ok:
            lines.append("  注意 : 同目录 ACB 层 JSON 全部无 performance（已知现象），分数切勿从那里取")
    return "\n".join(lines), None, 0


def report_deepswe(root, total_hint):
    tasks = scan_deepswe(root)
    csv_path = newest(find_all(root, "summary*.csv"))
    if not tasks and csv_path:
        return report_deepswe_csv(csv_path, total_hint)
    if not tasks:
        return None, "找不到 verifier/reward.json，也没有 summary*.csv", 1

    scored, rerun, pending = [], [], []
    for task, (_m, p, rec) in sorted(tasks.items()):
        if rec.get("reward") is None:
            pending.append((task, "NO_REWARD"))
            continue
        patch = p.replace(os.sep + "verifier", os.sep + "artifacts" + os.sep + "model.patch")
        patch_bytes = os.path.getsize(patch) if os.path.isfile(patch) else -1
        exc = ""
        exc_p = p.replace(os.sep + "verifier" + os.sep + "reward.json", os.sep + "exception.txt")
        if os.path.isfile(exc_p):
            try:
                exc = open(exc_p, encoding="utf-8", errors="ignore").read()
            except Exception:
                pass
        flag = classify(rec, patch_bytes, exc)
        scored.append((task, rec))
        if flag:
            rerun.append((task, flag, patch_bytes))

    total = total_hint or (len(tasks) if len(tasks) >= 100 else 113)
    full = sum(1 for _t, r in scored if r.get("reward") == 1)
    rate = full * 100.0 / total if total else 0
    partial = len(scored) - full - len(rerun)

    lines = [
        "  满分 : %d/%d = %.2f%%" % (full, total, rate),
        "  未满分(真实): %d    需重跑(故障): %d    未出分: %d" % (partial, len(rerun), len(pending)),
    ]
    if scored:
        mean_p = sum((r.get("partial") or 0) for _t, r in scored) / len(scored)
        lines.append("  平均 partial: %.4f" % mean_p)
    lines.append("  来源 : %s（%d 题 reward.json）" % (root, len(tasks)))
    if rerun:
        lines.append("  ── 需重跑（不能计入模型得分）──")
        for t, flag, pb in rerun:
            lines.append("    %-52s %-13s patch=%s B" % (t[:52], flag, pb))
    if pending:
        lines.append("  ── 未出分（中断/未启动）──")
        for t, flag in pending[:10]:
            lines.append("    %-52s %s" % (t[:52], flag))
    return "\n".join(lines), None, (1 if rerun or pending else 0)


def report_deepswe_csv(csv_path, total_hint):
    """从汇总后的 summary*.csv 取分（交付目录里通常只有 CSV，没有逐题 reward.json）。"""
    with open(csv_path, encoding="utf-8") as f:
        rows = list(csv.DictReader(f))
    if not rows:
        return None, "summary.csv 是空的: %s" % csv_path, 1

    full, rerun, pending, partial = 0, [], 0, 0
    for r in rows:
        reward = r.get("reward")
        if reward in (None, "", "None"):
            pending += 1
            continue
        try:
            rw = float(reward)
        except ValueError:
            pending += 1
            continue
        pb = r.get("patch_bytes")
        try:
            pb = int(pb) if pb not in (None, "") else -1
        except ValueError:
            pb = -1
        rec = {
            "apply_failed": 0,
            "p2p_total": int(float(r.get("p2p_total") or 0)),
            "p2p_passed": int(float(r.get("p2p_passed") or 0)),
        }
        flag = ""
        if rw != 1:
            flag = classify(rec, pb, r.get("exception") or "")
        if rw == 1:
            full += 1
        elif flag:
            rerun.append((r.get("task", "?"), flag, pb))
        else:
            partial += 1

    total = total_hint or len(rows)
    lines = [
        "  满分 : %d/%d = %.2f%%" % (full, total, full * 100.0 / total if total else 0),
        "  未满分(真实): %d    需重跑(故障): %d    未出分: %d" % (partial, len(rerun), pending),
        "  来源 : %s（%d 行）" % (csv_path, len(rows)),
    ]
    if rerun:
        lines.append("  ── 需重跑（不能计入模型得分）──")
        for t, flag, pb in rerun:
            lines.append("    %-52s %-13s patch=%s B" % (t[:52], flag, pb))
    return "\n".join(lines), None, (1 if rerun or pending else 0)


def guess_dataset(root):
    if scan_deepswe(root) or newest(find_all(root, "summary*.csv")):
        return "deep_swe"
    if scan_evalscope(root):
        return "mmlu_pro"
    if scan_acb_json(root):
        return "gsm8k"
    return None


def score_one(root, dataset, total_hint):
    if not os.path.isdir(root):
        return None, "路径不存在: %s" % root, 2
    ds = dataset if dataset and dataset != "auto" else guess_dataset(root)
    if ds in ("gsm8k", "auto"):
        return report_gsm8k(root)
    if ds in ("mmlu_pro", "mmlu", "mmlu-pro"):
        return report_mmlu(root)
    if ds in ("deep_swe", "deepswe"):
        return report_deepswe(root, total_hint)
    return None, "无法判断数据集类型（目录里没有可识别的结果文件）: %s" % root, 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--run", default=None, help="某一次运行的产物目录")
    ap.add_argument("--all", action="store_true", help="扫 --root 下所有 ACC-* 子目录")
    ap.add_argument("--root", default=".", help="--all 时的根目录")
    ap.add_argument("--dataset", default="auto",
                    choices=["auto", "gsm8k", "mmlu_pro", "deep_swe"])
    ap.add_argument("--total", type=int, default=None, help="DeepSWE 题目总数（默认 113 或目录题数）")
    ap.add_argument("--json", dest="json_out", default=None, help="把结论写成 JSON")
    args = ap.parse_args()

    results = {}
    rcs = []

    if args.all:
        allsub = sorted([d for d in glob.glob(os.path.join(args.root, "*")) if os.path.isdir(d)])
        dirs = [d for d in allsub if os.path.basename(d).upper().startswith("ACC-")]
        if not dirs:
            # 交付归档常见布局：<root>/gsm8k、<root>/mmlu-pro、<root>/deepswe
            dirs = [d for d in allsub if guess_dataset(d)]
        if not dirs:
            print("在 %s 下没找到 ACC-* 子目录，也没有可识别的结果目录" % args.root)
            return 2
        for d in dirs:
            name = os.path.basename(d)
            print("── %s  %s" % (name, d))
            text, err, rc = score_one(d, args.dataset, args.total)
            print(text if text else "  !! %s" % err)
            print()
            results[name] = {"dir": d, "text": text, "error": err}
            rcs.append(rc)
    else:
        if not args.run:
            print("需要 --run <目录> 或 --all --root <目录>")
            return 2
        print("── %s" % args.run)
        text, err, rc = score_one(args.run, args.dataset, args.total)
        print(text if text else "  !! %s" % err)
        results["run"] = {"dir": args.run, "text": text, "error": err}
        rcs.append(rc)

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump({"generated": __import__("datetime").datetime.now().isoformat(timespec="seconds"),
                       "results": results}, f, ensure_ascii=False, indent=2)
        print("JSON -> %s" % args.json_out)

    return 0 if all(rc == 0 for rc in rcs) else 1


if __name__ == "__main__":
    sys.exit(main())
