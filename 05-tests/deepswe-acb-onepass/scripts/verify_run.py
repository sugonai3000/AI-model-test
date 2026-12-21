#!/usr/bin/env python3
"""DeepSWE 运行自检 / 分诊工具 v3。

用途：一轮 ACB 运行结束后（或运行中随时）逐题核验 reward.json，并把结果分成三类：
      ① 满分  ② 未满分但属真实能力差异（保留，不重跑）
      ③ 运行期故障（必须重跑，绝不能计入模型得分）

为什么要分诊：ACB 面板的 passed 只看进程退出码，会误报；pier 写的
verifier/reward.json 才是唯一权威。而 reward=0 里混着两类完全不同的东西——
模型没做对，和环境/会话把 agent 搞挂了。不分开统计，得分会被系统性低估。

标记含义：
  APPLY_FAILED   补丁未能应用到本题仓库（几乎都是 verifier 环境串题）
  P2P_ALL_FAIL   通过用例全挂（p2p_total>0 且 p2p_passed=0），典型串题特征
  AGENT_KILLED   agent 阶段被信号杀死（NonZeroAgentExitCodeError exit=137）
  AGENT_ERROR    agent 阶段其他异常退出
  EMPTY_PATCH    补丁 0 字节且未满分 —— agent 压根没产出改动
                 ★ 实测案例：kea-atomic-signal-selectors 首轮 reward=0 且 patch=0，
                   重跑直接 12/12 满分。这类必须重跑，否则白丢一道题。
  missing_reward 无 reward.json（中断 / 未启动）
  no_trial       连 jobs 目录都没有

用法：
  python3 verify_run.py <runs/xxx/results/<ts>> [--csv=out.csv] [--total=113]
  退出码：0 = 无需重跑；1 = 存在运行期故障需重跑
"""
import json
import sys
from pathlib import Path


def classify(rec, exc_text, reward):
    if rec.get("apply_failed"):
        return "APPLY_FAILED"
    if exc_text and "NonZeroAgentExitCodeError" in exc_text:
        if "exit 137" in exc_text or "exit code 137" in exc_text:
            return "AGENT_KILLED"
        return "AGENT_ERROR"
    if rec.get("p2p_total", 0) > 0 and rec.get("p2p_passed", 0) == 0:
        return "P2P_ALL_FAIL"
    # 只在未满分时判空补丁，避免满分题误报
    if reward != 1 and rec.get("patch") == 0:
        return "EMPTY_PATCH"
    return ""


def main(root, csv_out=None, total=None):
    root = Path(root)
    base = root / "details" / "deep_swe"
    rows = []
    for task_dir in (sorted(base.glob("*")) if base.exists() else []):
        name = task_dir.name
        trials = sorted(task_dir.glob("jobs/*/*/"))
        if not trials:
            rows.append(dict(task=name, status="no_trial", patch=-1, flag="no_trial"))
            continue
        t = trials[-1]
        rw = t / "verifier" / "reward.json"
        pt = t / "artifacts" / "model.patch"
        exc = t / "exception.txt"
        exc_text = exc.read_text(errors="ignore") if exc.exists() else ""
        rec = dict(task=name, status="ok", patch=pt.stat().st_size if pt.exists() else -1)
        if rw.exists():
            try:
                d = json.loads(rw.read_text())
                rec.update(reward=d.get("reward"), f2p=d.get("f2p"), p2p=d.get("p2p"),
                           p2p_total=d.get("p2p_total", 0), p2p_passed=d.get("p2p_passed", 0),
                           f2p_total=d.get("f2p_total", 0), f2p_passed=d.get("f2p_passed", 0),
                           partial_score=d.get("partial", 0.0),
                           apply_failed=d.get("apply_failed", 0))
            except Exception:
                rec["status"] = "bad_reward_json"
        else:
            rec["status"] = "missing_reward"
        rec["flag"] = classify(rec, exc_text, rec.get("reward")) or rec["status"]
        rows.append(rec)

    scored = [r for r in rows if isinstance(r.get("reward"), (int, float))]
    solved = [r for r in scored if r.get("reward") == 1]
    RERUN = ("APPLY_FAILED", "AGENT_KILLED", "AGENT_ERROR",
             "P2P_ALL_FAIL", "EMPTY_PATCH", "bad_reward_json")
    rerun = [r for r in rows if r.get("flag") in RERUN]
    pending = [r for r in rows if r.get("flag") in ("missing_reward", "no_trial")]
    partial = [r for r in scored if r.get("reward") != 1 and r not in rerun]

    tot = total or len(rows)
    print(f"已评分 {len(scored)}  满分 {len(solved)}  "
          f"未满分(真实) {len(partial)}  需重跑(故障) {len(rerun)}  未出分 {len(pending)}  / {tot}")
    if scored:
        mean_p = sum((r.get("partial_score") or 0) for r in scored) / max(1, len(scored))
        f2p = sum(r.get("f2p_passed") or 0 for r in scored)
        f2pt = sum(r.get("f2p_total") or 0 for r in scored)
        p2p = sum(r.get("p2p_passed") or 0 for r in scored)
        p2pt = sum(r.get("p2p_total") or 0 for r in scored)
        print(f"平均 partial 分 = {mean_p:.4f}")
        if f2pt:
            print(f"用例级 F2P = {f2p}/{f2pt} = {100*f2p/f2pt:.2f}%")
        if p2pt:
            print(f"用例级 P2P = {p2p}/{p2pt} = {100*p2p/p2pt:.2f}%")
    print("-" * 96)
    for r in rows:
        f2p = f'{r.get("f2p_passed","-")}/{r.get("f2p_total","-")}'
        p2p = f'{r.get("p2p_passed","-")}/{r.get("p2p_total","-")}'
        flag = r.get("flag") or ""
        mark = "  <<<" if flag in RERUN else ""
        print("%-46s r=%-5s f2p=%-11s p2p=%-15s patch=%-7s %s%s" % (
            r["task"][:46], r.get("reward"), f2p, p2p, r.get("patch"), flag, mark))
    print("-" * 96)

    if rerun:
        print("【需重跑 · 运行期故障，不应计入模型得分】")
        for r in rerun:
            print("  %-46s %s  patch=%s" % (r["task"], r["flag"], r.get("patch")))
    if partial:
        print("【未满分 · 真实能力差异，保留不重跑】")
        for r in sorted(partial, key=lambda x: -(x.get("partial_score") or 0)):
            print("  %-44s partial=%-7.4f f2p %s/%s  p2p %s/%s" % (
                r["task"], r.get("partial_score") or 0,
                r.get("f2p_passed"), r.get("f2p_total"),
                r.get("p2p_passed"), r.get("p2p_total")))
    if pending:
        print(f"【未出分】{len(pending)} 题：" + ", ".join(r["task"] for r in pending[:10])
              + (" ..." if len(pending) > 10 else ""))

    if csv_out:
        import csv
        with open(csv_out, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=sorted({k for r in rows for k in r}))
            w.writeheader()
            w.writerows(rows)
        print(f"\nCSV 已写入 {csv_out}")

    return 0 if not rerun else 1


if __name__ == "__main__":
    argv = sys.argv[1:]
    pos = [a for a in argv if not a.startswith("--")]
    csvp = next((a.split("=", 1)[1] for a in argv if a.startswith("--csv=")), None)
    totp = next((int(a.split("=", 1)[1]) for a in argv if a.startswith("--total=")), None)
    sys.exit(main(pos[0] if pos else ".", csvp, totp))
