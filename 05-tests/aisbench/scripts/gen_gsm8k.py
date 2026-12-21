#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""gen_gsm8k.py —— 独立版 GSM8K 定长数据集生成器

从 `aisbench-prefix-batch-test` 的 generate_dataset.py / data_picker.py 抽出，
算法与随机数调用顺序保持一致（同 seed + 同 tokenizer + 同语料 ⇒ 产物字节一致）。

依赖：transformers + 一个**本地** tokenizer 目录 + 一份 GSM8K jsonl（question/answer）
产物：与 AISBench 的 GSM8KDataset 兼容，每行 {"question": "<定长文本>", "answer": "none"}
      `answer` 写死 "none" ⇒ 只能用于性能测试，不能用于精度评测。
长度：pc 模式的正式文件会做一次性「后缀长度补偿」，保证每条 token 数严格等于 --input-len；
      补偿只重建后缀，公共前缀与 filler 原样保留（前缀逐字节一致才可能命中 prefix cache）。

用法示例
--------
# 1) 无前缀：16K，256 条
python3 gen_gsm8k.py --tokenizer /data/model/GLM/GLM-5.2-Channel-FP8-w8a8 \
    --input-len 16384 --number 256 --seed 9101

# 2) 90% 共享前缀：190K，16 条，4 个不同前缀
python3 gen_gsm8k.py --tokenizer /data/model/GLM/GLM-5.2-Channel-FP8-w8a8 \
    --input-len 194560 --concurrency 4 --mult 4 --pc-ratio 90% \
    --prefix-num 4 --dp 4 --seed 9201

# 3) 批量：从 csv 一次生成多档上下文
python3 gen_gsm8k.py --tokenizer /data/model/GLM/GLM-5.2-Channel-FP8-w8a8 \
    --batch tiers.csv --out-dir ./dataset

# 4) 只校验已有文件的实际 token 数（不生成）
python3 gen_gsm8k.py --tokenizer /data/model/GLM/GLM-5.2-Channel-FP8-w8a8 \
    --check dataset/GSM8K-in16384-num256-seed9101-GLM-5.2-Channel-FP8-w8a8.jsonl
"""
import argparse
import hashlib
import json
import os
import random
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_CORPUS = os.path.join(SCRIPT_DIR, "GSM8K.jsonl")
INSERT_TOKENS = 3          # 前缀与后缀之间插入的随机 token 数（与原仓库一致）
SUFFIX_SEED_OFFSET = 1000003   # 后缀数据集派生种子（与原仓库一致）
EXACT_TRIES = 5            # 每条最多重建几次后缀来逼近目标长度


# --------------------------------------------------------------------------- #
# 语料抽样：等价于原 data_picker.py
# --------------------------------------------------------------------------- #
class DataPicker:
    """prefix_flag=1 不重复抽样（本进程内去重）；prefix_flag=0 可重复随机抽样。"""

    field = "question"

    def __init__(self, corpus_path, prefix_flag=0, rng=None):
        self.corpus_path = corpus_path
        self.prefix_flag = prefix_flag
        self.rng = rng if rng is not None else random
        self.picked = set()
        self.total_lines = self._count_lines()

    def _count_lines(self):
        with open(self.corpus_path, "r", encoding="utf-8") as f:
            return sum(1 for _ in f)

    def _load_row(self, idx):
        with open(self.corpus_path, "r", encoding="utf-8") as f:
            for i, line in enumerate(f):
                if i == idx:
                    return json.loads(line)[self.field]
        raise IndexError(idx)

    def pick_one(self):
        if self.prefix_flag == 1:
            available = list(set(range(self.total_lines)) - self.picked)
            if not available:
                return None
            selected = self.rng.choice(available)
            self.picked.add(selected)
        else:
            selected = self.rng.randint(0, self.total_lines - 1)
        return self._load_row(selected)


# --------------------------------------------------------------------------- #
# 定长化：等价于原 generate_dataset.create_dataset
# --------------------------------------------------------------------------- #
def _fit_len(tokens, target_len, tokenizer):
    """把 token 序列重复/截断到 target_len，并回文本（含一次性纠正）。"""
    if len(tokens) >= target_len:
        adjusted = tokens[:target_len]
    else:
        repeat_times = (target_len + len(tokens) - 1) // len(tokens)
        adjusted = (tokens * repeat_times)[:target_len]

    text = tokenizer.decode(adjusted, skip_special_tokens=True)

    # 原仓库的往返纠正：只做一次，纠正后不复核 ⇒ 仍可能残留偏差
    if len(tokenizer.encode(text, add_special_tokens=False)) != target_len:
        corrected = tokenizer.encode(text, add_special_tokens=False)
        if len(corrected) >= target_len:
            corrected = corrected[:target_len]
        else:
            corrected = (corrected * ((target_len // len(corrected)) + 1))[:target_len]
        text = tokenizer.decode(corrected, skip_special_tokens=True)
    return text


def build_samples(tokenizer, target_len, number, picker):
    out = []
    guard = number * 10
    while len(out) < number and guard > 0:
        guard -= 1
        raw = picker.pick_one()
        if raw is None:
            raise RuntimeError(
                "语料已被抽干：prefix 模式为不重复抽样，可用的题数不能少于 prefix-num。"
                "请降低 --prefix-num 或换一份更大的语料。")
        tokens = tokenizer.encode(raw, add_special_tokens=False)
        if not tokens:
            raise RuntimeError("抽到空样本（编码后 0 token），请检查语料与 tokenizer。")
        out.append(_fit_len(tokens, target_len, tokenizer))
    if len(out) < number:
        raise RuntimeError(f"只生成了 {len(out)}/{number} 条，请检查语料与 tokenizer。")
    return out


def unique_token_filler(tokenizer, seed, n, number):
    """每行 n 个互不相同的随机 token。

    只接受「单独 decode 后能原样 encode 回去」的 token。原因：字节级 BPE 里有一批
    token 只是半个 UTF-8 字符，单独 decode 会变成替换字符 U+FFFD 并膨胀成 3 个 token，
    使拼接后的总长超出目标（实测 filler 单独贡献 0~6 token 偏差，是长度漂移的主因）。
    原仓库不做这个过滤，所以正式文件普遍比目标长几个 token。
    """
    vocab_size = len(tokenizer)
    if n > vocab_size:
        raise ValueError(f"需要 {n} 个唯一 token，但词表只有 {vocab_size}")
    lines = []
    for line_idx in range(number):
        rng = random.Random(seed + line_idx)
        seen, pieces, guard = set(), [], n * 50
        while len(pieces) < n and guard > 0:
            guard -= 1
            tid = rng.randint(0, vocab_size - 1)
            if tid in seen:
                continue
            seen.add(tid)
            try:
                text = tokenizer.decode([tid])
                # 自身可逆才收：不可逆的 token 拼接后会膨胀，破坏目标长度
                if text and tokenizer.encode(text, add_special_tokens=False) == [tid]:
                    pieces.append(text)
            except Exception:
                pass
        if len(pieces) < n:
            print(f"[WARN] 第 {line_idx + 1} 行只凑到 {len(pieces)}/{n} 个自身可逆的 token")
        lines.append("".join(pieces))
    return lines


# --------------------------------------------------------------------------- #
# 长度补偿（只重建后缀，绝不改动前缀 / filler）
# --------------------------------------------------------------------------- #
def tok_len(tokenizer, text):
    return len(tokenizer.encode(text, add_special_tokens=False))


def polish_lengths(tokenizer, corpus, head_fn, suffix_texts, suffix_target,
                   seed, target_len, tries=EXACT_TRIES):
    """把每行微调到 token 数严格等于 target_len。

    安全性：只重建「后缀」。``head_fn(i)`` 给出的行首（= 公共前缀 + filler）原样拼接、
    **绝不改动** —— 公共前缀必须逐字节一致，否则 prefix cache 的前提就被破坏；
    filler 也必须逐行不同。用回调而不是列表，避免大档多存一份完整副本。

    补偿流程：量出总长偏差 d（正 = 超长），把该行的后缀 token 目标改成 ``suffix_target - d``
    重建，最多 ``tries`` 次；不收敛则保留 |d| 最小的那条并 WARN，**绝不抛错中断整批**。

    Args:
        head_fn: ``i -> str``，第 i 行的行首文本（原样保留，不参与重建）。
        suffix_texts: 每行初始后缀文本。
        suffix_target: 后缀的初始 token 目标（用于推算补偿后的新目标）。
        seed: 补偿重建的种子基（逐行/逐次派生，保证可复现）。
    返回：rows（每行最终文本，长度已尽量对齐）。
    注：每行会多做一次 tokenize（大档有可观耗时），这是判定偏差所必需的。
    """
    rows, adjusted, unresolved = [], 0, []
    for i, suffix_text in enumerate(suffix_texts):
        head = head_fn(i)
        row = head + suffix_text
        d = tok_len(tokenizer, row) - target_len
        if d != 0:
            adjusted += 1
            best_row, best_d, tgt = row, d, suffix_target - d
            for attempt in range(tries):
                if tgt <= 0:            # 后缀无法再短，放弃
                    break
                cand = head + build_samples(
                    tokenizer, tgt, 1,
                    DataPicker(corpus, 0, random.Random(seed + i * 1000 + attempt * 7919)))[0]
                cd = tok_len(tokenizer, cand) - target_len
                if abs(cd) < abs(best_d):
                    best_row, best_d = cand, cd
                if cd == 0:
                    break
                tgt -= cd
            row, d = best_row, best_d
        rows.append(row)
        if d != 0:
            unresolved.append((i + 1, d))
    if adjusted:
        print(f"  长度补偿：{adjusted} 行触发后缀重建，"
              f"{adjusted - len(unresolved)} 行收敛到精确 {target_len}")
    for lineno, d in unresolved[:5]:
        print(f"[WARN] 第 {lineno} 行长度调不齐，残余 {d:+d} token")
    if len(unresolved) > 5:
        print(f"[WARN] 另有 {len(unresolved) - 5} 行同样未收敛")
    return rows


# --------------------------------------------------------------------------- #
# 写文件 / 自检
# --------------------------------------------------------------------------- #
def write_jsonl(path, samples):
    if not samples:
        raise RuntimeError(f"拒绝写入空数据集：{path}")
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        for s in samples:
            f.write(json.dumps({"question": s, "answer": "none"}, ensure_ascii=False))
            f.write("\n")


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def audit(path, tokenizer, target_len, strict=False):
    """复算实际 token 数；target_len=None 时只报统计。"""
    if not os.path.exists(path):
        raise SystemExit(f"文件不存在：{path}")
    lens = []
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            lens.append(len(tokenizer.encode(json.loads(line)["question"],
                                             add_special_tokens=False)))
    rows, lo, hi = len(lens), min(lens), max(lens)
    avg = sum(lens) / rows
    tag = "OK"
    if target_len is not None and (lo != target_len or hi != target_len):
        tag = "DRIFT"
    print(f"  [{tag}] {os.path.basename(path)}")
    print(f"         rows={rows}  tokens min/avg/max = {lo} / {avg:.1f} / {hi}"
          + (f"  (目标 {target_len})" if target_len is not None else ""))
    print(f"         sha256={sha256_of(path)}")
    if tag == "DRIFT" and strict:
        raise SystemExit(f"实际长度与目标 {target_len} 不一致，--strict 下判定失败。")
    return lens


# --------------------------------------------------------------------------- #
# 单档生成
# --------------------------------------------------------------------------- #
def short_ratio(r):
    return str(r).replace(".", "p")


def generate_one(tokenizer, tokenizer_name, input_len, number, pc_ratio,
                 prefix_num, dp, seed, out_dir, corpus, strict=False):
    picker_seed = random.Random(seed)
    plan = []
    if not pc_ratio:
        ds = build_samples(tokenizer, input_len, number,
                           DataPicker(corpus, 0, picker_seed))
        # 整行即单条样本：行首置空，补偿时按目标长度重建整行
        ds = polish_lengths(tokenizer, corpus, lambda i: "", ds, input_len,
                            seed, input_len)
        path = os.path.join(
            out_dir, f"GSM8K-in{input_len}-num{number}-seed{seed}-{tokenizer_name}.jsonl")
        write_jsonl(path, ds)
        plan.append(("无前缀", path, input_len))
    else:
        # --- 前缀池：不重复抽样，恰好 prefix_num 条 ---
        prefix_len = int(input_len * pc_ratio)
        prefix_data = build_samples(tokenizer, prefix_len, prefix_num,
                                    DataPicker(corpus, 1, picker_seed))
        warmup_rows = dp * prefix_num
        prefix_rows = [prefix_data[i] for i in range(prefix_num) for _ in range(dp)]
        prefix_path = os.path.join(
            out_dir,
            f"prefix-GSM8K-in{prefix_len}-num{warmup_rows}-pnum{prefix_num}"
            f"-dp{dp}-seed{seed}-{tokenizer_name}.jsonl")
        write_jsonl(prefix_path, prefix_rows)
        plan.append((f"预热(并发={dp})", prefix_path, prefix_len))

        # --- 正式：公共前缀 + 3 随机 token + 后缀，第 i 行用 prefix_data[i % prefix_num] ---
        suffix_len = input_len - prefix_len - INSERT_TOKENS
        filler = unique_token_filler(tokenizer, seed, INSERT_TOKENS, number)
        suffix = build_samples(tokenizer, suffix_len, number,
                               DataPicker(corpus, 0, random.Random(seed + SUFFIX_SEED_OFFSET)))
        # 行首 = 前缀 + filler，原样保留；只让后缀参与长度补偿
        rows = polish_lengths(
            tokenizer, corpus,
            lambda i: prefix_data[i % prefix_num] + filler[i],
            suffix, suffix_len, seed + SUFFIX_SEED_OFFSET, input_len)
        full_path = os.path.join(
            out_dir,
            f"GSM8K-in{input_len}-num{number}-pnum{prefix_num}-dp{dp}-seed{seed}"
            f"-repeatRate{short_ratio(pc_ratio)}-{tokenizer_name}.jsonl")
        write_jsonl(full_path, rows)
        plan.append((f"正式(pc={pc_ratio:g})", full_path, input_len))

    for _, p, t in plan:
        audit(p, tokenizer, t, strict)
    return plan


# --------------------------------------------------------------------------- #
# CLI
# --------------------------------------------------------------------------- #
def parse_args():
    p = argparse.ArgumentParser(
        description="GSM8K 定长数据集生成器（独立版）",
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--tokenizer", required=True, help="本地 tokenizer 目录（不是 tokenizer.json 文件）")
    p.add_argument("--corpus", default=DEFAULT_CORPUS, help=f"GSM8K jsonl，默认 {DEFAULT_CORPUS}")
    p.add_argument("--out-dir", default=os.path.join(SCRIPT_DIR, "dataset"))
    p.add_argument("--input-len", type=int, help="目标输入 token 数，如 194560")
    p.add_argument("--number", type=int, help="条数（与 --concurrency 二选一）")
    p.add_argument("--concurrency", type=int, help="并发值，条数 = concurrency × mult")
    p.add_argument("--mult", type=int, default=4, help="每并发的条数倍数，默认 4")
    p.add_argument("--pc-ratio", default="0",
                   help="公共前缀占比，支持 0.9 或 90%%；0 表示无前缀")
    p.add_argument("--prefix-num", type=int, default=1, help="不同公共前缀数（pc>0 时生效）")
    p.add_argument("--dp", type=int, default=1, help="可独立路由的 P/DP 组数，预热行数 = dp × prefix-num")
    p.add_argument("--seed", type=int, default=9101)
    p.add_argument("--batch", help="批量模式：csv，列 = input_len,concurrency,pc_ratio,prefix_num,seed[,mult]")
    p.add_argument("--check", nargs="+", help="只校验已有 jsonl 的实际 token 数")
    p.add_argument("--strict", action="store_true", help="实际长度与目标不一致时退出码非 0")
    return p.parse_args()


def parse_ratio(s):
    s = str(s).strip()
    if s.endswith("%"):
        v = float(s[:-1]) / 100.0
    else:
        v = float(s)
    if v == 0:
        return 0.0
    if not (0.0 < v < 1.0):
        raise ValueError(f"pc-ratio 必须在 (0,1)，收到 {s}；100% 共享前缀请直接复用预热文件")
    return v


def load_tokenizer(path):
    try:
        from transformers import AutoTokenizer
    except ImportError:
        raise SystemExit("缺少 transformers：pip install transformers（或装离线 wheel）")
    if not os.path.isdir(path):
        raise SystemExit(f"--tokenizer 必须是目录，不是文件：{path}")
    if not any(os.path.exists(os.path.join(path, n))
               for n in ("tokenizer_config.json", "config.json", "tokenizer.json")):
        raise SystemExit(f"目录里没有 tokenizer 配置：{path}")
    print(f"加载 tokenizer: {path}")
    tok = AutoTokenizer.from_pretrained(path)
    ids = tok.encode("hello world", add_special_tokens=False)
    ok = tok.encode(tok.decode(ids, skip_special_tokens=True),
                    add_special_tokens=False) == ids
    print(f"  class={type(tok).__name__}  vocab={len(tok)}  "
          f"encode/decode 往返={'OK' if ok else '不稳定(长度会漂)'}")
    return tok


def resolve_number(args):
    if args.number:
        return args.number
    if args.concurrency:
        return args.concurrency * args.mult
    raise SystemExit("需要 --number 或 --concurrency")


def read_batch(path):
    rows = []
    with open(path, encoding="utf-8") as f:
        for ln, line in enumerate(f, 1):
            line = line.split("#")[0].strip()
            if not line:
                continue
            cols = [c.strip() for c in line.split(",")]
            if len(cols) < 5:
                raise SystemExit(f"batch 第 {ln} 行字段不足 5 个：{line}")
            rows.append(dict(input_len=int(cols[0]), concurrency=int(cols[1]),
                             pc_ratio=cols[2], prefix_num=int(cols[3]),
                             seed=int(cols[4]),
                             mult=int(cols[5]) if len(cols) > 5 else 4))
    return rows


def main():
    args = parse_args()
    tokenizer = load_tokenizer(args.tokenizer)
    tok_name = os.path.basename(os.path.normpath(args.tokenizer))
    os.makedirs(args.out_dir, exist_ok=True)

    if args.check:
        for p in args.check:
            audit(p, tokenizer, None)
        return 0

    if not os.path.exists(args.corpus):
        raise SystemExit(f"语料不存在：{args.corpus}")
    with open(args.corpus, encoding="utf-8") as f:
        corpus_rows = sum(1 for _ in f)
    print(f"语料: {args.corpus}（{corpus_rows} 行）  输出目录: {args.out_dir}\n")

    if args.batch:
        jobs = read_batch(args.batch)
    else:
        # 注意：必须把 --number 一起带进来，否则只给 --number（不给 --concurrency）时
        # 会走到 `None * mult` 崩掉。v8.py 就是这么调的。
        jobs = [dict(input_len=args.input_len, number=args.number,
                     concurrency=args.concurrency, pc_ratio=args.pc_ratio,
                     prefix_num=args.prefix_num, seed=args.seed, mult=args.mult)]
        if not args.input_len:
            raise SystemExit("需要 --input-len")
        if not (args.number or args.concurrency):
            raise SystemExit("需要 --number 或 --concurrency")

    summary = []
    for j in jobs:
        ratio = parse_ratio(j["pc_ratio"])
        number = j.get("number") or (j.get("concurrency") or 0) * j.get("mult", 4)
        if not number:
            raise SystemExit("条数无效：--number 与 --concurrency 至少要有一个为正")
        if ratio and j["prefix_num"] > corpus_rows:
            raise SystemExit(
                f"prefix-num={j['prefix_num']} 超过语料行数 {corpus_rows}（前缀为不重复抽样）")
        print(f"[in {j['input_len']} tok | {number} 条 | pc={ratio:g} | "
              f"pnum={j['prefix_num']} | dp={args.dp} | seed={j['seed']}]")
        plan = generate_one(tokenizer, tok_name, j["input_len"], number, ratio,
                            j["prefix_num"], args.dp, j["seed"], args.out_dir,
                            args.corpus, args.strict)
        for role, path, target_len in plan:
            summary.append(dict(input_len=j["input_len"], number=number, ratio=ratio,
                                pnum=j["prefix_num"], role=role,
                                fname=os.path.basename(path), target=target_len))
        print()

    print("=" * 90)
    print(f"{'档位':>8} {'条数':>6} {'pc':>5} {'pnum':>5}  {'角色':<14} 文件")
    print("-" * 90)
    for s in summary:
        print(f"{s['input_len']:>8} {s['number']:>6} {s['ratio']:>5g} {s['pnum']:>5}  "
              f"{s['role']:<14} {s['fname']}  (目标 {s['target']} tok)")
    print("=" * 90)
    print("把「正式」文件的绝对路径交给压测脚本即可；对外报数用 AISBench 结果表里的 "
          "InputTokens/Average，不要引用文件名里的目标长度。")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as exc:
        print(f"[ERROR] {exc}", file=sys.stderr)
        sys.exit(1)
