#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""探测「固定数值前缀」可行性：能否用一个固定单元无损重复到目标 token 数。

背景
----
走 OpenAI 兼容接口（/v1/chat/completions）只能传**字符串**，服务端必须用
它自己的 tokenizer 重新编码 ⇒ `decode → encode` 往返不保证可逆
（字节级 BPE 存在跨边界合并）。

所以"直接指定 token id"这条路在 chat 接口上是堵死的 —— token id 必须先
decode 成文本才能发出去，回来时可能已经不是原来的序列（官方 FAQ 自认
`range(100)` → 只剩 35 个 token）。

可行的替代是：找一个**固定文本单元** u，使得重复 k 次后 token 数不变：
    tok_len(u * k) == k * tok_len(u)
满足这条的 u 就能精确构造任意长度（余数再补）。

判据的关键：不是「单个 token 自身可逆」（那是必要非充分），而是**整串可逆**。

用法
----
python3 probe_fixed_prefix.py --tokenizer /data/model/GLM/GLM-5.2-Channel-FP8-w8a8 \
    --target 175104

python3 probe_fixed_prefix.py --tokenizer /data/model/GLM/GLM-5.2-Channel-FP8-w8a8 \
    --target 175104 --corpus GSM8K.jsonl
"""
import argparse
import json
import os
import random


def tok_len(tok, s):
    return len(tok.encode(s, add_special_tokens=False))


def probe(tok, unit, target):
    """返回探测结果；单元本身太长（无法重复 2 次）时返回 None。"""
    if not unit:
        return None
    m = tok_len(tok, unit)
    if m <= 0 or m > target // 2:
        return None
    k = target // m
    total = tok_len(tok, unit * k)
    return {"unit": unit, "unit_tok": m, "times": k, "total": total,
            "exact": total == target, "delta": total - target}


def vocab_units(tok, n, seed):
    """词表里随机抽单个 token，取其 decode 结果（要求非纯空白）。"""
    vocab, rng, out, seen = len(tok), random.Random(seed), [], set()
    for _ in range(n * 4):
        if len(out) >= n:
            break
        tid = rng.randrange(vocab)
        if tid in seen:
            continue
        seen.add(tid)
        try:
            t = tok.decode([tid])
        except Exception:
            continue
        if t and t.strip():
            out.append(t)
    return out


def corpus_units(path, limit):
    out = []
    try:
        with open(path, encoding="utf-8") as f:
            for i, line in enumerate(f):
                if i >= limit:
                    break
                try:
                    q = (json.loads(line).get("question") or "").strip()
                except Exception:
                    continue
                if q:
                    out.append(q[:160])
    except OSError:
        return []
    return out


def manual_units():
    return ["A ", "A", "1", "0", "1234567890", "\n", "\n\n",
            " ab", " the", " ,", "中文", "。\n"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tokenizer", required=True)
    ap.add_argument("--target", type=int, required=True,
                    help="目标 token 数（如 175104 = 190K 档 90%% 前缀）")
    ap.add_argument("--corpus", default=None, help="可选 GSM8K.jsonl")
    ap.add_argument("--vocab-probe", type=int, default=200)
    ap.add_argument("--corpus-limit", type=int, default=200)
    ap.add_argument("--seed", type=int, default=9101)
    a = ap.parse_args()

    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(a.tokenizer)
    print(f"tokenizer = {type(tok).__name__}   vocab={len(tok)}   目标 {a.target} token")
    print()

    groups = [("手工单元", manual_units()),
              ("词表单 token", vocab_units(tok, a.vocab_probe, a.seed))]
    if a.corpus and os.path.isfile(a.corpus):
        cu = corpus_units(a.corpus, a.corpus_limit)
        groups.append(("GSM8K 句子原样", list(cu)))
        groups.append(("GSM8K 句子 + 硬边界(\\n\\n)", [u + "\n\n" for u in cu]))
    elif a.corpus:
        print(f"[WARN] 语料不存在，跳过：{a.corpus}\n")

    hits, misses = [], []
    for tag, units in groups:
        results = [r for r in (probe(tok, u, a.target) for u in units) if r]
        ok = [r for r in results if r["exact"]]
        print(f"[{tag}]  候选 {len(units)} 个 / 可探测 {len(results)} 个 / 精确命中 {len(ok)} 个")
        show = sorted(ok or results, key=lambda r: (not r["exact"], abs(r["delta"])))
        for r in show[:4]:
            mark = "OK " if r["exact"] else "DIFF"
            print(f"    {mark} {r['unit_tok']:>4} tok/单元 x {r['times']:>7} 次 = "
                  f"{r['total']} (差 {r['delta']:+d})   {r['unit'][:34]!r}")
        hits += ok
        misses += [r for r in results if not r["exact"]]
        print()

    print("=" * 72)
    if hits:
        best = max(hits, key=lambda r: r["unit_tok"])
        print(f"结论：可以精确构造。最佳单元 {best['unit_tok']} tok，"
              f"重复 {best['times']} 次 = {best['total']}（目标 {a.target}）")
        print(f"      单元 = {best['unit'][:60]!r}")
        print()
        print("下一步：余数补齐（{0} 个 token）".format(a.target - best["total"]))
        print("      用「自身可逆」的 token 逐个追加，每次追加后复核总长，")
        print("      seed 固定即可保证前缀逐字节可复现。")
    else:
        print("结论：本组候选里没有能精确命中的单元。")
        if misses:
            near = min(misses, key=lambda r: abs(r["delta"]))
            print(f"      最接近的是 {near['unit'][:40]!r}（差 {near['delta']:+d}），")
            print("      说明存在跨边界合并——需要改成「逐 token 拼 + 总长复核」的做法。")
    print()
    print("提醒：即使本地精确，走 /v1/chat/completions 时服务端仍会套 chat_template，")
    print("      实际 InputTokens 必然 ≠ 目标值。对外报数一律用 AISBench 的 InputTokens/Average。")


if __name__ == "__main__":
    main()
