"""检查分片索引与文件存在性，不加载权重。"""
import json
import sys
from pathlib import Path

def check(index):
    base = index.resolve().parent
    names = set(json.loads(index.read_text(encoding="utf8"))["weight_map"].values())
    if not names:
        raise ValueError("权重索引为空")
    for name in sorted(names):
        part = (base / name).resolve()
        if not part.is_relative_to(base) or not part.is_file() or not part.stat().st_size:
            raise ValueError(f"分片不可用 {name}")
    return len(names)

if __name__ == "__main__":
    print("分片数", check(Path(sys.argv[1])))
