"""Offline checks after tools/package.py."""
import csv
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile

import yaml
from openpyxl import load_workbook


def run(*args, reject=False):
    result = subprocess.run([sys.executable, *args], capture_output=True)
    if reject:
        assert result.returncode != 0, args
    else:
        result.check_returncode()


version = yaml.safe_load(Path("06-reports/inference-report/manifest.yaml").read_text(encoding="utf8"))["version"]
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    with zipfile.ZipFile(Path("dist") / f"inference-report-{version}.zip") as package:
        package.extractall(root)
    script = next(root.rglob("report.py"))
    sample = script.with_name("example.csv")
    out = root / "output"
    run(script, sample, out)
    sheet = load_workbook(out / "report.xlsx").active
    assert [sheet[k].value for k in ("P2", "R2", "R3", "Q4")] == [99, 100, 150, 80]
    assert "示例数据" in (out / "report.html").read_text(encoding="utf8")
    lines = sample.read_text(encoding="utf8").splitlines()
    for row in (lines[1], lines[1].replace("demo-perf-1", "bad").replace(",99,", ",101,")):
        bad = root / "invalid.csv"
        bad.write_text("\n".join(lines + [row]), encoding="utf8")
        run(script, bad, root / "invalid", reject=True)
        assert not (root / "invalid").exists()

data = Path("07-datasets")
with (data / "registry.csv").open(encoding="utf-8-sig") as f:
    digest = next(row for row in csv.DictReader(f) if row["name"] == "example")["sha256"]
args = [data / "inspect_jsonl.py", data / "example.jsonl", "--fields", "question", "answer"]
run(*args, "--expected", "2", "--sha256", digest)
run(*args, "--expected", "3", reject=True)
run(*args, "--sha256", "0" * 64, reject=True)
print("Report and dataset checks passed")
