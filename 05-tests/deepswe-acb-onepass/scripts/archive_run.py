#!/usr/bin/env python3
"""把一轮 DeepSWE 运行的结果目录整理成「日志 + 产出 + 汇总」同目录的可交付快照。

用法: archive_run.py <run_dir> <run_label>
  run_dir  例如 runs/ds113_c2
  run_label 例如 "round1-interrupted-20261107"
产出:
  <run_dir>/summary.csv         逐题明细（含 f2p/p2p/partial/状态/异常）
  <run_dir>/summary.json        同上，机器可读
  <run_dir>/MANIFEST.txt        本轮清单、时间、计数、环境
  <run_dir>/logs/               由调用方复制的日志
"""
import csv, json, os, pathlib, shutil, subprocess, sys, datetime

run_dir = pathlib.Path(sys.argv[1]).resolve()
label = sys.argv[2] if len(sys.argv) > 2 else run_dir.name
res = sorted((run_dir / "results").glob("*/"))
ts_dir = res[-1] if res else None
base = ts_dir / "details" / "deep_swe" if ts_dir else None

rows = []
if base and base.is_dir():
    for d in sorted(base.glob("*")):
        jobs = sorted(d.glob("jobs/*/*/"))
        rec = dict(task=d.name, job=jobs[-1].name if jobs else "", status="", reward="",
                   f2p_passed="", f2p_total="", p2p_passed="", p2p_total="",
                   partial="", patch_bytes="", exception="")
        if jobs:
            j = jobs[-1]
            rw = j / "verifier" / "reward.json"
            pt = j / "artifacts" / "model.patch"
            ex = j / "exception.txt"
            if pt.exists():
                rec["patch_bytes"] = pt.stat().st_size
            if ex.exists() and ex.stat().st_size:
                txt = ex.read_text(errors="ignore")
                first = next((l.strip() for l in txt.splitlines() if l.strip()), "")
                rec["exception"] = first[:200]
            if rw.exists():
                try:
                    o = json.loads(rw.read_text())
                    fp = o.get("f2p_passed", 0) or 0
                    ft = o.get("f2p_total", 0) or 0
                    pp = o.get("p2p_passed", 0) or 0
                    ptt = o.get("p2p_total", 0) or 0
                    tot = ft + ptt
                    rec.update(reward=o.get("reward"), f2p_passed=fp, f2p_total=ft,
                               p2p_passed=pp, p2p_total=ptt,
                               partial=round((fp + pp) / tot, 6) if tot else 0.0)
                    if o.get("apply_failed"):
                        rec["status"] = "APPLY_FAILED"
                    elif o.get("reward") == 1:
                        rec["status"] = "PASS"
                    else:
                        rec["status"] = "FAIL"
                except Exception as e:
                    rec["status"] = "BAD_REWARD_JSON"
            else:
                rec["status"] = "INTERRUPTED_NO_REWARD"
        else:
            rec["status"] = "NOT_STARTED"
        rows.append(rec)

fields = list(rows[0].keys()) if rows else ["task"]
with open(run_dir / "summary.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields); w.writeheader(); w.writerows(rows)
(run_dir / "summary.json").write_text(json.dumps(rows, ensure_ascii=False, indent=1))

scored = [r for r in rows if r["status"] in ("PASS", "FAIL", "APPLY_FAILED")]
passed = [r for r in scored if r["status"] == "PASS"]
def m(k):
    return round(sum(float(r[k] or 0) for r in scored) / len(scored), 6) if scored else 0
manifest = []
manifest.append(f"DeepSWE 运行快照 · {label}")
manifest.append("=" * 60)
manifest.append(f"生成时间      : {datetime.datetime.now():%Y-%m-%d %H:%M:%S}")
manifest.append(f"结果目录      : {run_dir}")
manifest.append(f"结果时间戳    : {ts_dir.name if ts_dir else '<none>'}")
manifest.append("")
manifest.append(f"题目目录总数  : {len(rows)}")
manifest.append(f"已评分        : {len(scored)}")
manifest.append(f"  其中满分    : {len(passed)}  ({len(passed)/max(1,len(scored))*100:.2f}%)")
manifest.append(f"  未满分      : {len(scored)-len(passed)}")
manifest.append(f"无 reward     : {len(rows)-len(scored)}  (中断/未启动/异常)")
manifest.append(f"平均 partial  : {m('partial')*100:.2f}%")
manifest.append("")
manifest.append("状态分布:")
from collections import Counter
for k, v in Counter(r["status"] for r in rows).most_common():
    manifest.append(f"  {k:22s} {v}")
manifest.append("")
manifest.append("无 reward 的题目:")
for r in rows:
    if r["status"] not in ("PASS", "FAIL", "APPLY_FAILED"):
        manifest.append(f"  {r['task']}  [{r['status']}]  patch={r['patch_bytes']}  {r['exception'][:90]}")
manifest.append("")
manifest.append("本目录内容:")
manifest.append("  results/<时间戳>/details/deep_swe/<题>/jobs/<时间>/")
manifest.append("      ├── agent/            轨迹（trajectory.json / mini-swe-agent.txt）")
manifest.append("      ├── artifacts/model.patch   agent 产出的补丁")
manifest.append("      ├── verifier/reward.json    真分（唯一权威）")
manifest.append("      ├── verifier/test-stdout.txt 测试输出")
manifest.append("      └── trial.log         该题完整调度日志")
manifest.append("  logs/                 本轮 ACB 主日志 + 串题哨兵日志")
manifest.append("  summary.csv           逐题明细")
manifest.append("  summary.json          机器可读")
(run_dir / "MANIFEST.txt").write_text("\n".join(manifest) + "\n")
print("\n".join(manifest))
