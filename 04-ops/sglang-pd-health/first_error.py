"""Print first matching line number per current-run log without leaking log text."""
import argparse
import re
from pathlib import Path

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("logs", nargs="+", type=Path)
pattern = re.compile(r"out of memory|OOMKilled|address already in use|traceback|connection refused|timed out|NCCL WARN|RCCL WARN|segmentation fault|\b(?:error|fatal)\b", re.I)
code = 0
for path in p.parse_args().logs:
    try:
        with path.open(encoding="utf8", errors="replace") as lines:
            for number, line in enumerate(lines, 1):
                hit = pattern.search(line)
                if hit:
                    print(path.name, number, hit.group())
                    code = max(code, 1)
                    break
            else:
                print(path.name, "no matching line")
    except OSError:
        print(path.name, "unreadable")
        code = 2
raise SystemExit(code)
