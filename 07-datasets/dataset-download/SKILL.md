---
name: dataset-download
description: 从 ModelScope 下载精度题库或性能语料，按版本和文件筛选，核验摘要并复用本地副本。
---

# 魔搭数据集下载

先查 [别名表](catalog.json)，也可传 owner/repo。在 [本仓库的魔搭数据集别名表](catalog.json) 与对应的 [魔搭数据集页面](https://www.modelscope.cn/datasets) 核实许可、分支、划分、文件名和容量。受限数据由使用者在本机完成授权。只取需要的文件，省略 --pattern 将下载整个仓库。以下命令在解压后的 Skill 目录执行，需 Python 3.10+。

~~~bash
python -m pip install -r requirements.txt
python scripts/download.py math500 --revision master --pattern test.jsonl --output ./math500-test --min-free-gib 1
python scripts/download.py math500 --revision master --pattern test.jsonl --output ./math500-test --check-only
~~~

数据在 math500-test/data/test.jsonl。dataset_info.json 保存仓库、请求版本、筛选条件及每个非隐藏文件的字节数与 SHA-256。单文件可用 --sha256 指定可信摘要。--pattern 可重复，--min-free-gib 是下载前的可用空间门槛。重复命令先比对本地清单，冲突或损坏即退出。分支会移动，复用不会联网刷新，复现实验应固定版本并留存摘要，更新请另选目录。

下载示例已用魔搭 modelscope.dataset_snapshot_download 1.40.3 实测。MATH-500 master 的 test.jsonl 有 500 条 problem、answer，摘要记录在本地 dataset_info.json。目录中的许可证字段只是数据卡声明，使用前须读原始许可。记录许可和评分规则。别名仅定位仓库，下载不会自动转换 Parquet 或适配评测器。
