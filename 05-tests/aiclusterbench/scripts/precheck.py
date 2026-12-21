#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""压测前自检：换环境后先跑这一条，把「配置没改干净」挡在开跑之前。

查五类问题
  1. 占位符残留      <VIP> / <user> / <engine-ip> / MODEL_NAME 之类
  2. target 不一致   cases.yaml / smoke.yaml / knee.yaml 三份必须同源
  3. 路径可疑        inferencex_path 必须指 _acb_bench_serving.py，且同目录要有
                     benchmark_serving.py；tokenizer 目录要齐 6 个文件
  4. 用例完整性      每档 num_prompts_per_conc、SLO 是否给全，长上下文是否收了并发
  5. 运行时          acb 在不在 PATH、acb list 能不能列出 inference_perf

用法
  python3 precheck.py                    # 全量检查，有问题返回 1
  python3 precheck.py --files cases.yaml # 只查指定文件
  python3 precheck.py --warn-only        # 只看不改（恒返回 0）

注意：tokenizer / inferencex 的路径若是远端路径，本机看不到属正常，只报 WARN 不报 FAIL。
"""
import argparse
import os
import shutil
import subprocess
import sys

try:
    import yaml
except ImportError:
    sys.exit("需要 pyyaml：python3 -m pip install pyyaml")

DEFAULT_FILES = ["cases.yaml", "smoke.yaml", "knee.yaml"]

# 换环境后不该再出现的字面量
BAD_TOKENS = ["<VIP>", "<port>", "<served-model-name>", "<engine-ip>",
              "<user>", "<WORK_ROOT>", "MODEL_NAME", "CHANGE_ME", "TODO"]

TOKENIZER_FILES = ["tokenizer.json", "tokenizer_config.json", "config.json",
                   "configuration.json", "generation_config.json",
                   "chat_template.jinja"]

FAILS = []
WARNS = []


def fail(msg):
    FAILS.append(msg)


def warn(msg):
    WARNS.append(msg)


def load(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return yaml.safe_load(f)
    except Exception as e:
        fail("%s 解析失败：%s" % (path, e))
        return None


def dump_target(t):
    """把 target 段拍平成 {k: v}，用于跨文件比对（忽略 None）"""
    return {k: v for k, v in (t or {}).items() if v is not None}


def check_placeholders(path, doc):
    raw = open(path, "r", encoding="utf-8").read()
    hit = [t for t in BAD_TOKENS if t in raw]
    if hit:
        fail("%s 仍有占位符/旧环境字面量：%s" % (path, "、".join(hit)))


def check_target(path, doc):
    t = doc.get("target") or {}
    for k in ("api_url", "model", "tokenizer_path", "inferencex_path", "metrics_url"):
        if not t.get(k):
            warn("%s 缺 target.%s（可留空，但对应的采集/切分能力会缺）" % (path, k))

    url = str(t.get("api_url") or "")
    if url and not url.rstrip("/").endswith("/v1"):
        warn("%s target.api_url 建议以 /v1 结尾，当前：%s" % (path, url))

    ixp = str(t.get("inferencex_path") or "")
    if ixp:
        if os.path.basename(ixp) != "_acb_bench_serving.py":
            fail("%s inferencex_path 必须指 _acb_bench_serving.py（官方脚本会相对导入失败），当前：%s"
                 % (path, ixp))
        elif os.path.isdir(os.path.dirname(ixp)):
            sib = os.path.join(os.path.dirname(ixp), "benchmark_serving.py")
            if not os.path.isfile(sib):
                fail("%s 适配器旁边没有 benchmark_serving.py：%s" % (path, sib))
        else:
            warn("%s inferencex_path 在本机不可见（远端路径属正常）：%s" % (path, ixp))

    tk = str(t.get("tokenizer_path") or "")
    if tk and os.path.isdir(tk):
        miss = [f for f in TOKENIZER_FILES if not os.path.isfile(os.path.join(tk, f))]
        if miss:
            fail("%s tokenizer 目录缺文件：%s" % (path, "、".join(miss)))
    elif tk:
        warn("%s tokenizer_path 在本机不可见（远端路径属正常）：%s" % (path, tk))

    if t.get("infer_backend") == "openai-chat" and t.get("infer_endpoint") not in (None, "/chat/completions"):
        fail("%s infer_backend=openai-chat 但 infer_endpoint=%s，两者须配对"
             % (path, t.get("infer_endpoint")))


def check_cases(path, doc):
    run = doc.get("run") or {}
    npc = run.get("num_prompts_per_conc")
    if npc != 10:
        warn("%s run.num_prompts_per_conc=%s，方案口径是 10（每档请求数 = 并发×10）" % (path, npc))

    base = run.get("concurrency") or []
    if base and base[0] != 1:
        warn("%s 并发阶梯没从 1 起：%s" % (path, base))

    for c in doc.get("cases") or []:
        cid = c.get("id", "?")
        if not c.get("ttft_p90_ms") or not c.get("tpot_p90_ms"):
            fail("%s 用例 %s 缺 ttft_p90_ms / tpot_p90_ms" % (path, cid))
        mode = c.get("perf_mode")
        if mode == "standard":
            isl = (c.get("isl") or [])
            if not isl:
                fail("%s 用例 %s 是 standard 但没有 isl" % (path, cid))
            if not c.get("osl"):
                fail("%s 用例 %s 缺 osl" % (path, cid))
            # 长上下文必须显式收窄并发
            if isl and max(isl) >= 65536 and not c.get("concurrency"):
                warn("%s 用例 %s 是长上下文但没单独收窄并发，容易整档超时" % (path, cid))
        elif mode == "agentic":
            a = c.get("agentic") or {}
            if not a.get("max_context_length"):
                warn("%s 用例 %s 是 agentic 但没给 max_context_length（远程模式必填）" % (path, cid))


def check_runtime():
    acb = shutil.which("acb")
    if not acb:
        warn("PATH 里找不到 acb，压测前记得 export PYTHONPATH 并装好环境（bash env_setup.sh）")
        return
    try:
        out = subprocess.run([acb, "list"], capture_output=True, text=True, timeout=60)
        if out.returncode != 0:
            fail("acb list 失败（多为缺 colorlog，跑 bash env_setup.sh）")
        elif "inference_perf" not in (out.stdout or ""):
            fail("acb list 里没有 inference_perf，检查 backend 插件是否就位")
    except Exception as e:
        warn("acb list 执行异常：%s" % e)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--files", nargs="*", default=None, help="要检查的 yaml（默认三份）")
    ap.add_argument("--warn-only", action="store_true")
    ap.add_argument("--no-runtime", action="store_true", help="跳过 acb 运行时探测")
    args = ap.parse_args()

    files = args.files or [f for f in DEFAULT_FILES if os.path.isfile(f)]
    if not files:
        sys.exit("当前目录下找不到 cases.yaml / smoke.yaml / knee.yaml")

    targets = {}
    for path in files:
        doc = load(path)
        if not doc:
            continue
        check_placeholders(path, doc)
        check_target(path, doc)
        check_cases(path, doc)
        targets[path] = dump_target(doc.get("target"))

    # 三份 target 必须同源（两两比对）
    keys = sorted(targets)
    for i in range(len(keys)):
        for j in range(i + 1, len(keys)):
            a, b = targets[keys[i]], targets[keys[j]]
            diff = [k for k in set(a) | set(b) if a.get(k) != b.get(k)]
            if diff:
                fail("%s 与 %s 的 target 不一致：%s" % (keys[i], keys[j], "、".join(sorted(diff))))

    if not args.no_runtime:
        check_runtime()

    print("=== 检查文件 ===")
    for f in files:
        print("  %s" % f)
    if WARNS:
        print("\n=== WARN (%d) ===" % len(WARNS))
        for w in WARNS:
            print("  - %s" % w)
    if FAILS:
        print("\n=== FAIL (%d) ===" % len(FAILS))
        for f in FAILS:
            print("  - %s" % f)
        print("\n有 %d 项硬错误，改完再开跑。" % len(FAILS))
        return 0 if args.warn_only else 1
    print("\n=== OK === 没有硬错误，可以冒烟。" + ("（有 %d 条 WARN，自行判断）" % len(WARNS) if WARNS else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
