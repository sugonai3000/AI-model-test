#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""check_prefix.py —— 压测前的 prefix cache 前提校验（只读，不生成/不修改任何文件）

用法：
    python3 check_prefix.py --tokenizer /path/to/tokenizer \
        --prefix-file dataset/prefix-GSM8K-in175104-num16-pnum4-dp4-seed9201-xxx.jsonl \
        --full-file   dataset/GSM8K-in194560-num16-pnum4-dp4-seed9201-repeatRate0p9-xxx.jsonl

共享前缀长度、目标长度、预期不同前缀数**默认都从文件名的 in/pnum 数字推断**，
文件名不规范时再用 --prefix-len / --target-len / --prefix-num 覆盖。
`--prefix-num` 不是算法输入，只是"我预期有几个不同前缀"这条断言 —— 用来发现
"前缀池没生效"或"拿错了文件"；推断不出来就不做这条断言。

校验项：
  1. 预热文件：每条的 token 数 == 共享前缀长度；去重后**不同前缀数**是否符合预期
  2. 正式文件：每条 token 数 == 目标长度
  3. 每条正式请求的前 N 个 token 是否**真的**等于某个预热前缀（token 级，不是文本级）
  4. 同组（共用同一前缀的请求）两两之间的最长公共前缀是否**恰好** == N
     —— 若 **大于 N**，说明 filler 没把边界打断，实测命中率会**高于**标称 pc 比例，
        这份数据的 pc 结论就不成立，必须修数据后重跑
  5. 跨组最长公共前缀（预期远小于 N；若也 ≈ N，说明前缀池没起作用）
"""
import argparse
import json
import os
import re
import sys

# 存储每条请求的前这么多个 token 就够做全部判定（避免大档占内存）
WINDOW_EXTRA = 64


def parse_args():
    p = argparse.ArgumentParser(description="prefix cache 前提校验（只读）")
    p.add_argument("--tokenizer", required=True, help="本地 tokenizer 目录")
    p.add_argument("--prefix-file", required=True, help="预热数据集 jsonl")
    p.add_argument("--full-file", required=True, help="正式数据集 jsonl")
    p.add_argument("--prefix-len", type=int, default=None, help="共享前缀 token 数（默认从文件名推断）")
    p.add_argument("--target-len", type=int, default=None, help="正式请求目标 token 数（默认从文件名推断）")
    p.add_argument("--prefix-num", type=int, default=None, help="预期不同前缀数（默认不校验）")
    p.add_argument("--lcp-tol", type=int, default=8,
                   help="共享深度低于前缀长度的容差（默认 8）。拼接处 BPE 合并会"
                        "让前缀末尾 1~2 个 token 与独立编码不同，属正常；"
                        "超过该容差才判为「前缀没真正共享」")
    return p.parse_args()


def infer_len(path, args_value, kind):
    if args_value:
        return args_value
    m = re.search(r"in(\d+)-", os.path.basename(path))
    if not m:
        raise SystemExit(f"无法从文件名推断 {kind}，请显式传参：{path}")
    return int(m.group(1))


def infer_pnum(path, args_value):
    """预期「不同公共前缀数」。默认从文件名的 pnum<数字> 推断，推断不出就不校验。"""
    if args_value:
        return args_value
    m = re.search(r"pnum(\d+)", os.path.basename(path))
    return int(m.group(1)) if m else None


def load_tokenizer(path):
    try:
        from transformers import AutoTokenizer
    except ImportError:
        raise SystemExit("缺少 transformers")
    if not os.path.isdir(path):
        raise SystemExit(f"--tokenizer 必须是目录：{path}")
    return AutoTokenizer.from_pretrained(path)


def read_questions(path):
    with open(path, encoding="utf-8") as f:
        return [json.loads(line)["question"] for line in f if line.strip()]


def lcp_len(a, b):
    n = 0
    for x, y in zip(a, b):
        if x != y:
            break
        n += 1
    return n


def main():
    args = parse_args()
    tok = load_tokenizer(args.tokenizer)
    enc = lambda s: tok.encode(s, add_special_tokens=False)   # noqa: E731

    prefix_len = infer_len(args.prefix_file, args.prefix_len, "前缀长度")
    target_len = infer_len(args.full_file, args.target_len, "目标长度")
    want_pnum = infer_pnum(args.prefix_file, args.prefix_num)
    print(f"tokenizer = {type(tok).__name__}  vocab={len(tok)}")
    print(f"共享前缀长度 = {prefix_len}   正式目标长度 = {target_len}")
    print(f"预期不同前缀数 = {want_pnum if want_pnum is not None else '未指定（跳过该断言）'}"
          + ("（从文件名 pnum 推断）" if want_pnum is not None and not args.prefix_num else ""))
    print()

    ok = True

    # ---------- 预热文件 ----------
    pfx_texts = read_questions(args.prefix_file)
    pfx_ids = [enc(t)[:prefix_len + WINDOW_EXTRA] for t in pfx_texts]
    pfx_lens = [len(enc(t)) for t in pfx_texts]
    uniq_prefixes, seen = [], {}
    for i, t in enumerate(pfx_texts):
        if t not in seen:
            seen[t] = len(uniq_prefixes)
            uniq_prefixes.append(pfx_ids[i])
    print(f"[预热] {os.path.basename(args.prefix_file)}")
    print(f"       行数 {len(pfx_texts)}   每条 token {min(pfx_lens)}~{max(pfx_lens)}"
          f"   (目标 {prefix_len})")
    if min(pfx_lens) != prefix_len or max(pfx_lens) != prefix_len:
        ok = False
        print(f"       ✗ 预热文件长度不等于共享前缀长度 {prefix_len}")
    print(f"       去重后不同前缀数 = {len(uniq_prefixes)}")
    if want_pnum is not None and len(uniq_prefixes) != want_pnum:
        ok = False
        print(f"       ✗ 与预期 {want_pnum} 不符"
              f"（预期来自 {'--prefix-num' if args.prefix_num else '文件名 pnum'}）"
              f"：前缀池没按计划生效，或拿错了文件")
    if len(uniq_prefixes) == 0:
        raise SystemExit("  预热文件为空")
    if len(uniq_prefixes) == 1 and want_pnum not in (None, 1):
        ok = False
        print("       ✗ 只有 1 个前缀，前缀池没起作用")
    print()

    # ---------- 正式文件 ----------
    full_texts = read_questions(args.full_file)
    full_ids = [enc(t)[:prefix_len + WINDOW_EXTRA] for t in full_texts]
    full_lens = [len(enc(t)) for t in full_texts]
    print(f"[正式] {os.path.basename(args.full_file)}")
    print(f"       行数 {len(full_texts)}   每条 token {min(full_lens)}~{max(full_lens)}"
          f"   (目标 {target_len})")
    if min(full_lens) != target_len or max(full_lens) != target_len:
        ok = False
        print(f"       ✗ 正式文件长度不等于目标 {target_len}")
    print()

    # ---------- token 级前缀匹配 + 分组 ----------
    # 用「与各前缀的 LCP 取最大」来归属，而不是要求前 N 个 token 逐个相等：
    # 拼接处在 BPE 里可能把前缀末尾的 1~2 个 token 与 filler 首 token 合并，
    # 导致前缀区间末尾少数 token 与独立编码的结果不同。这类差异 ≤1 个 cache block，
    # 对命中率结论无影响，所以低侧给 --lcp-tol 容差；高侧（filler 没打断）仍然严格。
    tol = args.lcp_tol
    groups, weaker, unmatched = {}, [], []
    for r, ids in enumerate(full_ids):
        lcps = [lcp_len(ids, pids) for pids in uniq_prefixes]
        best = max(lcps)
        if best < prefix_len - tol:
            unmatched.append((r + 1, best))
            continue
        groups.setdefault(lcps.index(best), []).append(r)
        if best != prefix_len:
            weaker.append((r + 1, best))

    matched = sum(len(v) for v in groups.values())
    print("token 级前缀匹配（按 LCP 取最大归属，容差 %d token）：" % tol)
    print(f"       命中 {matched}/{len(full_texts)}"
          + (" ✅" if matched == len(full_texts) else " ✗"))
    if weaker:
        short = ", ".join(f"第 {n} 行 {v}（差 {prefix_len - v}）" for n, v in weaker[:8])
        print(f"       其中 {len(weaker)} 行共享深度 = {min(v for _, v in weaker)}"
              f"（比标称少 ≤{max(prefix_len - v for _, v in weaker)} token，"
              f"属拼接处合并，按 16/32 token 块对齐后 ≤1 个 block，可接受）：{short}")
    if unmatched:
        ok = False
        print(f"       ✗ 未命中行号（与任一前缀的 LCP 都远小于 {prefix_len}）："
              f"{[n for n, _ in unmatched[:10]]}")
        print(f"         各自最大 LCP：{[(n, v) for n, v in unmatched[:10]]}")
    if len(groups) != len(uniq_prefixes):
        ok = False
        print(f"       ✗ 只有 {len(groups)} 个前缀被用到，预热池里有 {len(uniq_prefixes)} 个")

    # ---------- 同组两两最长公共前缀 ----------
    print(f"\n同组内两两最长公共前缀（低侧容差 {tol} token；min > {prefix_len} 视为 filler 失效）：")
    for k in sorted(groups):
        rows = groups[k]
        pairs = [(rows[i], rows[j]) for i in range(len(rows)) for j in range(i + 1, len(rows))]
        if not pairs:
            print(f"       前缀#{k}: 只被 {len(rows)} 条复用（无法两两比较）")
            continue
        lcps = [lcp_len(full_ids[a], full_ids[b]) for a, b in pairs]
        dist = len({full_ids[r][prefix_len] for r in rows if len(full_ids[r]) > prefix_len})
        lo, hi = min(lcps), max(lcps)
        if lo > prefix_len:
            flag = "✗"
            ok = False
        elif lo < prefix_len - tol:
            flag = "✗"
            ok = False
        else:
            flag = "✅"
        print(f"       前缀#{k}: 复用 {len(rows)} 条   LCP min/max = {lo}/{hi}"
              f"   前缀后首 token 种类数 = {dist}   {flag}")
        if lo > prefix_len:
            print(f"         ✗ LCP 均大于 {prefix_len}：filler 没打断边界，"
                  f"实测命中率会高于标称 pc 比例，这份数据的 pc 结论不成立")
        elif lo < prefix_len - tol:
            print(f"         ✗ LCP 小于 {prefix_len - tol}：前缀没真正共享")
        elif lo != prefix_len or hi > prefix_len:
            print(f"         （正常波动：min < {prefix_len} 是拼接处合并；"
                  f"max > {prefix_len} 是某两条的 filler 首 token 撞了。"
                  f"块对齐后差异 ≤1 个 block，不影响 pc 结论）")

    # ---------- 跨组 ----------
    print("\n跨组最长公共前缀（预期远小于共享前缀长度）：")
    keys = sorted(groups)
    worst_v, worst_pair = 0, None
    for i in range(len(keys)):
        for j in range(i + 1, len(keys)):
            a, b = groups[keys[i]][0], groups[keys[j]][0]
            v = lcp_len(full_ids[a], full_ids[b])
            if v > worst_v:
                worst_v, worst_pair = v, (keys[i], keys[j])
    if len(keys) > 1:
        where = f"（前缀#{worst_pair[0]} vs #{worst_pair[1]}）" if worst_pair else "（所有跨组前缀互不相同）"
        print(f"       max = {worst_v}{where}" + ("  ✅" if worst_v < prefix_len
                                                 else "  ✗ 跨组也共享到前缀长度，前缀池形同虚设"))
        if worst_v >= prefix_len:
            ok = False
    else:
        print("       只有一个前缀，跳过")

    print("\n" + ("=" * 60))
    print("结论：" + ("✅ pc 前提成立，可以压测" if ok else "✗ 存在问题，先修数据再压测"))
    return 0 if ok else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        sys.exit(1)
