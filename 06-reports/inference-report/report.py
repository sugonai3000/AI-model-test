"""Render one row per run. All input values must be reviewed before delivery."""
import argparse
import csv
import math
from pathlib import Path
from html import escape
from openpyxl import Workbook
from openpyxl.styles import Font, PatternFill

parser = argparse.ArgumentParser()
parser.add_argument("csv", type=Path)
parser.add_argument("output", type=Path)
args = parser.parse_args()
fields = Path(__file__).with_name("example.csv").read_text(encoding="utf-8-sig").splitlines()[0].split(",")
rows = []
seen = set()
with args.csv.open(encoding="utf-8-sig", newline="") as f:
    reader = csv.DictReader(f)
    if reader.fieldnames != fields:
        parser.error("Expected columns from example.csv")
    for i, r in enumerate(reader, 2):
        if None in r or None in r.values() or not all(r[k].strip() for k in ("run","model","quant","dataset")):
            parser.error(f"Row {i}: missing fields or extra columns")
        if r["run"] in seen:
            parser.error(f"Duplicate run at row {i}")
        seen.add(r["run"])
        for key in fields[3:]:
            if key in ("dataset","cache"):
                continue
            if not r[key] and key not in ("cards","success","total"):
                r[key] = None
                continue
            try:
                x = float(r[key]) if key in fields[-3:] else int(r[key])
            except ValueError:
                parser.error(f"Row {i}: invalid {key}")
            if not math.isfinite(x) or x < 0:
                parser.error(f"Row {i}: invalid {key}")
            r[key] = x
        if not r["cards"] or not r["total"] or r["success"] > r["total"] or r["concurrency"] == 0:
            parser.error(f"Row {i}: invalid counts")
        correct, tps = r["correct"], r["output_tps"]
        if correct is not None and correct > r["success"]:
            parser.error(f"Row {i}: correct exceeds success")
        if correct is None and tps is None:
            parser.error(f"Row {i}: missing score and throughput")
        rows.append(list(r.values()) + [round(100*r["success"]/r["total"], 3),
            None if correct is None else round(100*correct/r["total"], 3),
            None if tps is None else round(tps/r["cards"], 3)])
if not rows:
    parser.error("No records")
title = "推理测试明细" + (" · 示例数据" if any(str(r[0]).startswith("demo-") for r in rows) else "")
headers = "运行编号 模型 量化 卡数 数据集 输入 输出 缓存 并发 总数 成功 正确 TTFT-P90(ms) TPOT-P90(ms) 输出(tok/s) 成功率(%) 准确率(%) 单卡(tok/s)".split()
book = Workbook()
sheet = book.active
sheet.title = title
sheet.freeze_panes = "C2"
sheet.append(headers)
for cell in sheet[1]:
    cell.font = Font(bold=True, color="FFFFFF")
    cell.fill = PatternFill("solid", fgColor="17445F")
    sheet.column_dimensions[cell.column_letter].width = 21
for row in rows:
    sheet.append(row)
    for cell in sheet[sheet.max_row]:
        if isinstance(cell.value, str):
            cell.data_type = "s"
sheet.auto_filter.ref = sheet.dimensions
html = f"""<!doctype html><meta charset=utf-8><title>{title}</title>
<style>body{{font:14px sans-serif;color:#163654;margin:3%}}table{{border-collapse:collapse}}
th,td{{padding:8px;text-align:right;border-bottom:1px solid #dce7ef;white-space:nowrap}}
th{{background:#17445f;color:white}}tr:nth-child(even){{background:#eff6fa}}
@page{{size:A3 landscape;margin:10mm}}@media print{{body{{font-size:9pt;margin:0}}td,th{{padding:4px}}}}</style>
<h1>{title}</h1><p>共 {len(rows)} 轮 · 准确率按全部样本计算 · 空缺表示未提供 · 仅在相同条件下比较</p>
<table><thead><tr>""" + "".join(f"<th>{h}</th>" for h in headers) + "</tr></thead><tbody>"
for row in rows:
    html += "<tr>" + "".join("<td>"+escape(str(x) if x is not None else "—")+"</td>" for x in row) + "</tr>"
html += "</tbody></table><h2>各轮单卡输出吞吐 · tok/s</h2>"
peak = max((row[-1] or 0 for row in rows), default=0) or 1
for row in rows:
    if row[-1] is not None:
        html += f'<p>{escape(row[0])}　<meter style="width:45%" max="{peak}" value="{row[-1]}"></meter> {row[-1]}</p>'
args.output.mkdir(parents=True, exist_ok=False)
book.save(args.output/"report.xlsx")
(args.output/"report.html").write_text(html, encoding="utf8")
