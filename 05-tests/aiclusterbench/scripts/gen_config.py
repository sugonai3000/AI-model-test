#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
把 cases.yaml 展开成 acb 能直接吃的 benchmark 配置文件。

每个用例生成一份独立 YAML + 独立 output_dir，这样：
  · 各用例产物互不覆盖
  · 打屏日志、结果 JSON、监控指标天然按用例隔离

用法：
  python3 gen_config.py --cases cases.yaml --out configs_gen          # 生成全部
  python3 gen_config.py --cases cases.yaml --out configs_gen --list   # 只列 case id
  python3 gen_config.py --cases cases.yaml --out configs_gen --case TC-6.2-01
"""

import argparse
import os
import sys

try:
    import yaml
except ImportError:
    sys.exit("需要 pyyaml：python3 -m pip install pyyaml")


def load_cases(path):
    with open(path, "r", encoding="utf-8") as f:
        return yaml.safe_load(f)


def build_benchmark(case, run_cfg, vendor="cpu"):
    """组装 benchmark 条目：用例字段优先，缺的从全局 run 段继承。"""
    bench = {
        "name": "inference_perf",
        "vendor": vendor,
        "backend": "inferencex",
        "test_dimension": "performance",
        "perf_mode": case["perf_mode"],
    }

    # 并发阶梯：用例可覆盖（长上下文要收敛）
    bench["concurrency"] = case.get("concurrency", run_cfg["concurrency"])
    bench["num_prompts_per_conc"] = run_cfg["num_prompts_per_conc"]

    if case["perf_mode"] == "agentic":
        # agentic 没有合成长度，isl/osl/prefix 一律不传
        bench.update(case.get("agentic") or {})
    else:
        bench["isl"] = case["isl"]
        bench["osl"] = case["osl"]
        bench["prefix"] = case.get("prefix", 0)
        # warmup：每档先打的预热请求数。实测首档不给 warmup 会让 TTFT p90 虚高 10 倍
        bench["warmups"] = int(case.get("warmups", 8))
        # prefix=0 → 无共享前缀 → 前缀缓存不可能命中，即方案要求的"关闭"
    return bench


def build_config(case, doc, outdir):
    target = doc["target"]
    run_cfg = doc["run"]

    # 用例级 agentic 参数里可能带 max_context_length 等，归到 benchmark 级
    cfg = {
        "output_dir": outdir,
        "docker": {"skip": True},
        "ansible": {"enable": False},
        "monitor": {"enable": False},
    }

    inference = {
        "api_url": target["api_url"],
        "model": target["model"],
        "skip_api_check": target.get("skip_api_check", False),
        "api_key": target.get("api_key", "EMPTY"),
        "infer_backend": target.get("infer_backend", "openai-chat"),
        "infer_endpoint": target.get("infer_endpoint", "/chat/completions"),
        "save_raw_perf_details": run_cfg["save_raw_perf_details"],
        "server_metrics": run_cfg["server_metrics"],
        "metrics_interval_sec": run_cfg["metrics_interval_sec"],
        "metric_percentiles": run_cfg["metric_percentiles"],
        "num_prompts_per_conc": run_cfg["num_prompts_per_conc"],
    }
    # tokenizer 只在确实有路径时才传，避免把空串当路径
    if target.get("tokenizer_path"):
        inference["tokenizer_path"] = target["tokenizer_path"]

    # metrics_url：ACB 的 resolve_metrics_url() 会拿 api_url 去掉尾部 /v1 再拼
    # /metrics，即 http://<router>:9922/metrics —— router 是 Rust 实现，没有这个
    # 路由，必然 404（server_metrics 因此恒为 unavailable）。必须在配置里显式
    # 指定引擎自己的 Prometheus 端点（sglang --enable-metrics 暴露在 8000 端口
    # 同一个 HTTP server 上）。
    if target.get("metrics_url"):
        inference["metrics_url"] = target["metrics_url"]
    # agentic 模式下逐 URL 检查“服务已排空”的并发点卫兵读的是这个列表；
    # standard 模式用不到，配了也不影响。
    if target.get("server_metrics_urls"):
        inference["server_metrics_urls"] = target["server_metrics_urls"]

    # 压测后端脚本：指向随脚本一起下发的兼容实现。
    # 相对路径按「本脚本所在目录」展开成绝对路径，因为 acb 是在自己的
    # 子进程里按字符串路径去执行它，cwd 不可控。
    ixp = target.get("inferencex_path")
    if ixp:
        # 注意：脚本可能在 Windows 上生成配置、再拿到 Linux 上执行，
        # 此时 os.path.isabs("/public/...") 在 Windows 上会误判为 False，
        # 于是被拼上盘符变成 D:/public/...。凡是以 "/" 开头的都按
        # Linux 绝对路径原样保留，只有真正的相对路径才展开成本地目录。
        if not (os.path.isabs(ixp) or ixp.startswith("/")):
            ixp = os.path.join(os.path.dirname(os.path.abspath(__file__)), ixp)
        inference["inferencex_path"] = ixp

    # vendor 决定 acb 用哪个厂商插件采集设备信息。本机是 DCU，
    # 用 nvidia 会在 collector 阶段抛 "No CUDA GPUs are available"，
    # 导致结果 JSON 根本不落盘（日志里只有 "No results to save"）。
    # 纯 API 压测本身不需要设备采集，故默认 cpu。
    vendor = run_cfg.get("vendor", "cpu")
    cfg["aiclusterbench"] = {
        "vendor": vendor,
        "backend": "inferencex",
        "inference": inference,
        "benchmarks": [build_benchmark(case, run_cfg, vendor)],
    }
    return cfg


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cases", default="cases.yaml")
    ap.add_argument("--out", default="configs_gen")
    ap.add_argument("--case", default=None, help="只生成指定用例")
    ap.add_argument("--list", action="store_true", help="只输出用例 id（每行一个）")
    ap.add_argument("--manifest", default=None, help="写 manifest.tsv 的路径")
    args = ap.parse_args()

    doc = load_cases(args.cases)
    run_cfg = doc["run"]
    cases = doc["cases"]

    if args.case:
        cases = [c for c in cases if c["id"] == args.case]
        if not cases:
            sys.exit("找不到用例 %s" % args.case)

    if args.list:
        for c in cases:
            print(c["id"])
        return

    os.makedirs(args.out, exist_ok=True)
    # 保持相对路径：脚本由 run_perf.sh 在自身目录下调用，相对路径才可跨机器搬
    root = run_cfg["output_root"].rstrip("/\\")
    rows = []

    for case in cases:
        cid = case["id"]
        outdir = os.path.join(root, cid).replace("\\", "/")
        os.makedirs(outdir, exist_ok=True)

        cfg = build_config(case, doc, outdir)
        path = os.path.join(args.out, cid + ".yaml")
        with open(path, "w", encoding="utf-8") as f:
            yaml.safe_dump(cfg, f, allow_unicode=True, sort_keys=False, default_flow_style=False)

        rows.append((cid, outdir, case.get("title", ""), path))
        print("[gen] %-12s -> %s" % (cid, path))

    mf = args.manifest or os.path.join(args.out, "manifest.tsv")
    with open(mf, "w", encoding="utf-8") as f:
        for cid, outdir, title, path in rows:
            f.write("%s\t%s\t%s\t%s\n" % (cid, outdir, title, path))
    print("[gen] manifest -> %s (%d 个用例)" % (mf, len(rows)))


if __name__ == "__main__":
    main()
