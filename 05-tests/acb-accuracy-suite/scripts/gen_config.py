#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""acc_cases.yaml → ACB 精度配置（一用例一份 yaml）+ manifest.tsv

用法：
    python3 gen_config.py --cases acc_cases.yaml --out configs_acc
    python3 gen_config.py --cases acc_cases.yaml --out configs_acc --case ACC-01 --limit 5
    python3 gen_config.py --cases acc_cases.yaml --out configs_acc --api-url http://1.2.3.4:9922/v1

为什么要有这一步：ACB 一次只能吃一份 yaml（一个 benchmark 段），而"三个数据集"
在参数上差异很大（128K vs 16K、要不要 thinking、要不要容器）。把差异集中在
acc_cases.yaml，这里只做翻译，避免手改 yaml 改漏一处导致口径不一致。
"""
import argparse
import json
import os
import sys

try:
    import yaml
except ImportError:
    sys.exit("需要 PyYAML：python3 -m pip install pyyaml（装了 evalscope 的环境里已有）")

# 精度的通用参数，按这个顺序输出（与实测配置同序，便于与历史日志 diff）
PARAM_ORDER = [
    "max_tokens", "temperature", "seed", "eval_batch_size",
    "judge_strategy", "request_timeout",
    "generation_config", "work_dir", "limit",
]


def emit(value, indent=0):
    """把 dict/list/标量渲染成 YAML 文本行（不依赖 PyYAML 的输出顺序/缩进风格）。"""
    pad = " " * indent
    out = []
    if isinstance(value, dict):
        for k, v in value.items():
            if isinstance(v, dict):
                if not v:
                    out.append("%s%s: {}" % (pad, k))
                else:
                    out.append("%s%s:" % (pad, k))
                    out.extend(emit(v, indent + 2))
            elif isinstance(v, list):
                if not v:
                    out.append("%s%s: []" % (pad, k))
                else:
                    out.append("%s%s:" % (pad, k))
                    out.extend(emit(v, indent + 2))
            else:
                out.append("%s%s: %s" % (pad, k, fmt(v)))
    elif isinstance(value, list):
        for item in value:
            if isinstance(item, dict):
                first = True
                for k, v in item.items():
                    head = "%s- " % pad if first else "%s  " % pad
                    if isinstance(v, (dict, list)):
                        if not v:
                            out.append("%s%s: %s" % (head, k, "{}" if isinstance(v, dict) else "[]"))
                        else:
                            out.append("%s%s:" % (head, k))
                            out.extend(emit(v, indent + 4))
                    else:
                        out.append("%s%s: %s" % (head, k, fmt(v)))
                    first = False
            elif isinstance(item, list):
                out.append("%s- %s" % (pad, json.dumps(item, ensure_ascii=False)))
            else:
                out.append("%s- %s" % (pad, fmt(item)))
    else:
        out.append("%s%s" % (pad, fmt(value)))
    return out


def fmt(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if v is None:
        return "null"
    return str(v)


def ordered(params):
    """按 PARAM_ORDER 排序，未列出的键保持原顺序追加在后。"""
    d = {}
    for k in PARAM_ORDER:
        if k in params:
            d[k] = params[k]
    for k, v in params.items():
        if k not in d:
            d[k] = v
    return d


def build_evalscope(case, target, run, outdir, limit):
    p = ordered(case.get("params") or {})
    if limit:
        p["limit"] = int(limit)
    bench = {
        "name": "inference_acc",
        "vendor": "cpu",
        "backend": "evalscope",
        "test_dimension": "accuracy",
        "dataset": case["dataset"],
        "dataset_path": run["dataset_path"],
    }
    bench.update(p)

    doc = {
        "output_dir": outdir,
        "docker": {"skip": True},
        "ansible": {"enable": False},
        "monitor": {"enable": False},
        "aiclusterbench": {
            "vendor": "cpu",
            "backend": "evalscope",
            "inference": {
                "api_url": target["api_url"],
                "model": target["model"],
                "api_key": target.get("api_key", "EMPTY"),
                "skip_api_check": False,
            },
            "benchmarks": [bench],
        },
    }
    return "\n".join(emit(doc)) + "\n"


def build_deepswe(case, target, run, outdir, limit):
    p = case.get("params") or {}
    dk = run.get("docker") or {}
    bench = {
        "name": "inference_acc",
        "backend": "deepswe",
        "test_dimension": "accuracy",
        "dataset": case["dataset"],
        "sample_seed": p.get("sample_seed", 0),
        "task_concurrency": p.get("task_concurrency", 4),
        "deep_swe_path": case["deep_swe_path"],
        "agent": p.get("agent", "mini-swe-agent"),
        "offline_agent": p.get("offline_agent", True),
        "offline_agent_asset_image": p.get("offline_agent_asset_image"),
        "task_timeout_seconds": p.get("task_timeout_seconds", 10800),
        "timeout": p.get("timeout", 691200),
        "pier_args": p.get("pier_args", []),
    }
    doc = {
        "output_dir": outdir,
        "docker": {"skip": True},
        "ansible": {"enable": False},
        "monitor": {"enable": False},
        "aiclusterbench": {
            "vendor": "nvidia",
            "backend": "deepswe",
            "inference": {
                # 容器里靠 --add-host local-vllm 指向宿主，不要写成集群 IP
                "api_url": "http://local-vllm:%s/v1" % dk.get("port", 9922),
                "api_key": target.get("api_key", "EMPTY"),
                "model": target["model"],
                "save_raw_acc_details": True,
            },
            "benchmarks": [bench],
        },
    }
    return "\n".join(emit(doc)) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cases", default="acc_cases.yaml")
    ap.add_argument("--out", default="configs_acc")
    ap.add_argument("--case", default=None, help="只生成某一个用例")
    ap.add_argument("--limit", default=None, help="每数据集抽样条数（冒烟用，写进 yaml 的 limit）")
    ap.add_argument("--api-url", default=None)
    ap.add_argument("--model", default=None)
    args = ap.parse_args()

    with open(args.cases, encoding="utf-8") as f:
        spec = yaml.safe_load(f)

    target = dict(spec.get("target") or {})
    run = dict(spec.get("run") or {})
    if args.api_url:
        target["api_url"] = args.api_url
    if args.model:
        target["model"] = args.model
    for k in ("api_url", "model"):
        if not target.get(k):
            sys.exit("acc_cases.yaml 的 target 缺少 %s" % k)

    out_root = os.path.abspath(run.get("output_root", "./outputs/acc"))
    os.makedirs(args.out, exist_ok=True)

    rows = []
    for case in spec.get("cases") or []:
        cid = case.get("id")
        if not cid:
            sys.exit("用例缺少 id: %r" % case)
        if args.case and cid != args.case:
            continue
        backend = case.get("backend", "evalscope")
        outdir = os.path.join(out_root, cid)
        if backend == "deepswe":
            text = build_deepswe(case, target, run, outdir, args.limit)
        elif backend == "evalscope":
            text = build_evalscope(case, target, run, outdir, args.limit)
        else:
            sys.exit("未知 backend: %s" % backend)

        cfg = os.path.join(args.out, "%s.yaml" % cid)
        with open(cfg, "w", encoding="utf-8") as f:
            f.write(text)
        rows.append((cid, backend, outdir, case.get("title", ""), cfg))

    if not rows:
        sys.exit("没有匹配的用例（--case %s）" % args.case)

    man = os.path.join(args.out, "manifest.tsv")
    with open(man, "w", encoding="utf-8") as f:
        f.write("case\tbackend\toutdir\ttitle\tcfg\n")
        for r in rows:
            f.write("\t".join(r) + "\n")

    for cid, backend, outdir, title, cfg in rows:
        print("%-8s %-11s %s" % (cid, backend, cfg))
        print("%-8s %-11s 产物 -> %s" % ("", "", outdir))
    print("manifest: %s" % man)


if __name__ == "__main__":
    main()
