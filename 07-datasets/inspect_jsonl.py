"""Audit JSONL without printing prompts or answers."""
import argparse
import hashlib
import json
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument("file", type=Path)
p.add_argument("--fields", nargs="+", required=True)
p.add_argument("--expected", type=int)
p.add_argument("--sha256")
p.add_argument("--text")
p.add_argument("--tokenizer")
p.add_argument("--length", type=int)
a = p.parse_args()
if bool(a.text) != bool(a.tokenizer) or (a.length is not None and not a.tokenizer):
    p.error("Supply --text and --tokenizer together for token checks")
if a.tokenizer:
    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(a.tokenizer, local_files_only=True, trust_remote_code=False)
digest = hashlib.sha256()
seen = set()
count = duplicates = 0
prefix = low = high = None
with a.file.open("rb") as f:
    for count, raw in enumerate(f, 1):
        digest.update(raw)
        try:
            item = json.loads(raw)
        except (ValueError, UnicodeError):
            p.error(f"Invalid JSON at line {count}")
        if not isinstance(item, dict) or any(k not in item or item[k] is None or not str(item[k]).strip() for k in a.fields):
            p.error(f"Missing field at line {count}")
        key = hashlib.sha256(json.dumps(item, sort_keys=True).encode()).digest()
        duplicates += key in seen
        seen.add(key)
        if a.tokenizer:
            if not isinstance(item.get(a.text), str):
                p.error(f"Missing text at line {count}")
            ids = tok.encode(item[a.text], add_special_tokens=False)
            n = len(ids)
            if not n or (a.length is not None and n != a.length):
                p.error(f"Token length mismatch at line {count}")
            low = n if low is None else min(low, n)
            high = n if high is None else max(high, n)
            if prefix is None:
                prefix = ids
            else:
                end = next((j for j,(x,y) in enumerate(zip(prefix,ids)) if x != y), min(n,len(prefix)))
                prefix = prefix[:end]
if not count or (a.expected is not None and count != a.expected):
    p.error(f"Unexpected count: {count}")
if a.sha256 and digest.hexdigest() != a.sha256.lower():
    p.error("Digest mismatch")
print(json.dumps(dict(rows=count, duplicate_rows=duplicates, sha256=digest.hexdigest(),
                      min_tokens=low, max_tokens=high, shared_tokens=len(prefix) if prefix and count>1 else None)))
