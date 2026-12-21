#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""复测配置生成器：每档一份 config、独立 output_dir、唯一 seed。

为什么需要
----------
ACB 调用 benchmark_serving.py 时不传 --seed，后者默认 seed=0 且每次运行都会
np.random.seed(0)。于是每个并发档生成的 prompt 序列都从同一个随机种子开始：
c=5 跑 prompts[0:50]，c=6 跑 prompts[0:60] —— 前 50 条逐字节相同。
在 radix cache 开启的情况下，后一档会直接命中前一档留下的 KV，TTFT 被系统性
压低，且随档位执行顺序漂移。

修法
----
perf_benchmark._build_command 会把 config 里的 model_profile 逐项翻成
--<key> <value> 传给 benchmark_serving.py，其中包含 --seed。
因此给每个并发档单独生成一份 config、写入不同 seed，即可让各档语料互不重叠；
同时每档单独一个 output_dir，避免结果互相覆盖。

用法
----
  # 只复测 64K 的 5/6/7/8 四档
  python3 gen_retest.py --plan "TC-6.2-03=5,6,7,8"

  # 多个用例，用分号分隔
  python3 gen_retest.py --plan "TC-6.2-03=5,6,7,8; TC-6.2-02=24,28,32"

  # 只生成一份 2 请求的冒烟配置，验证 seed 通道是否生效
  python3 gen_retest.py --plan "TC-6.2-03=1" --smoke

服务地址、模型名、tokenizer、压测后端一律从 --cases 指定的用例文件里的
target 段读取，不在这里重复配置。
"""
import argparse
import os
import sys

try:
    import yaml
except ImportError:
    sys.exit("需要 pyyaml：python3 -m pip install pyyaml")


def parse_plan(text):
    """'A=1,2; B=3' -> [('A', [1, 2]), ('B', [3])]"""
    out = []
    for chunk in text.split(";"):
        chunk = chunk.strip()
        if not chunk:
            continue
        if "=" not in chunk:
            sys.exit("--plan 格式应为 '用例ID=并发1,并发2'，实际：%s" % chunk)
        cid, concs = chunk.split("=", 1)
        out.append((cid.strip(),
                    [int(x) for x in concs.split(",") if x.strip()]))
    if not out:
        sys.exit("--plan 为空")
    return out


def seed_for(cid, conc):
    """为 (用例, 并发档) 派生唯一 seed，且远离历史使用的 0。"""
    n = int(cid.split("-")[-1])
    return 900000 + n * 1000 + conc * 10


def build_config(target, case, conc, npc, out_root, smoke=False):
    tag = "%s_c%d" % (case["id"], conc)
    if smoke:
        tag = "SMOKE_" + tag

    inference = {
        "api_url": target["api_url"],
        "model": target["model"],
        "skip_api_check": target.get("skip_api_check", False),
        "api_key": target.get("api_key", "EMPTY"),
        "infer_backend": target.get("infer_backend", "openai-chat"),
        "infer_endpoint": target.get("infer_endpoint", "/chat/completions"),
        "save_raw_perf_details": True,
        "server_metrics": True,
        "metrics_interval_sec": 2.0,
        "metric_percentiles": [90, 99],
        "num_prompts_per_conc": npc,
    }
    for key in ("tokenizer_path", "metrics_url", "inferencex_path",
                "server_metrics_urls"):
        if target.get(key):
            inference[key] = target[key]

    cfg = {
        "output_dir": "%s/%s" % (out_root.rstrip("/"), tag),
        "docker": {"skip": True},
        "ansible": {"enable": False},
        "monitor": {"enable": False},
        "aiclusterbench": {
            "vendor": "cpu",
            "backend": "inferencex",
            "inference": inference,
            "benchmarks": [{
                "name": "inference_perf",
                "vendor": "cpu",
                "backend": "inferencex",
                "test_dimension": "performance",
                "perf_mode": "standard",
                "save_raw_perf_details": True,
                "concurrency": [conc],
                "num_prompts_per_conc": npc,
                "isl": [case["isl"][0]],
                "osl": case["osl"],
                "prefix": 0,
                # 关键：透传 --seed，让本档语料与其它档完全不同
                "model_profile": {"seed": seed_for(case["id"], conc)},
            }],
        },
    }
    return tag, cfg


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cases", default="cases.yaml",
                    help="用例文件，服务参数与 ISL/OSL 从这里读")
    ap.add_argument("--plan", required=True,
                    help='复测计划，如 "TC-6.2-03=5,6,7,8; TC-6.2-02=28,32"')
    ap.add_argument("--out", default="configs_retest",
                    help="配置输出目录")
    ap.add_argument("--out-root", default="./outputs/retest2",
                    help="产物根目录（写进每份 config 的 output_dir）")
    ap.add_argument("--npc", type=int, default=10,
                    help="每档请求数 = 并发 × 该值")
    ap.add_argument("--smoke", action="store_true",
                    help="只生成一份 2 请求的冒烟配置")
    args = ap.parse_args()

    doc = yaml.safe_load(open(args.cases, encoding="utf-8"))
    target = doc["target"]
    by_id = {c["id"]: c for c in doc["cases"]}

    plan = parse_plan(args.plan)
    os.makedirs(args.out, exist_ok=True)
    rows = []

    for cid, concs in plan:
        if cid not in by_id:
            sys.exit("%s 里没有用例 %s" % (args.cases, cid))
        case = by_id[cid]
        for conc in (concs[:1] if args.smoke else concs):
            npc = 2 if args.smoke else args.npc
            tag, cfg = build_config(target, case, conc, npc,
                                    args.out_root, args.smoke)
            path = os.path.join(args.out, tag + ".yaml")
            with open(path, "w", encoding="utf-8") as f:
                yaml.safe_dump(cfg, f, allow_unicode=True, sort_keys=False)
            rows.append((tag, cfg["output_dir"], path))
            print("[gen] %-18s isl=%-6s c=%-4d npc=%-3d seed=%d"
                  % (tag, case["isl"][0], conc, npc,
                     seed_for(cid, conc)))

    mf = os.path.join(args.out, "manifest.tsv")
    with open(mf, "w", encoding="utf-8") as f:
        for tag, outdir, path in rows:
            f.write("%s\t%s\t%s\n" % (tag, outdir, path))
    print("[gen] %d 份配置 -> %s" % (len(rows), mf))


if __name__ == "__main__":
    main()
