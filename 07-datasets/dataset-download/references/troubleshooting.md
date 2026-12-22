# MATH-500 文件筛选与复核

本次用 ModelScope 1.40.3 访问 HuggingFaceH4/MATH-500 的 master 分支。筛选 *.parquet 返回零文件，改用 test.jsonl 后得到 500 条记录，problem 和 answer 均存在，重复行数为 0。分支内容可能变化，以下摘要只对应这次快照。

命令从解压后的 Skill 根目录执行。使用仓库源码时把 scripts/inspect_jsonl.py 换成 ../inspect_jsonl.py。

~~~bash
python scripts/download.py math500 --revision master --pattern test.jsonl --output ./math500-test --check-only --sha256 35dc41080a3680858b27fa7e0533d2d547825316fc5dafe5d316f4ccc5a06132
python scripts/inspect_jsonl.py ./math500-test/data/test.jsonl --fields problem answer --expected 500
~~~

第一步要求已按主文档示例下载。摘要变化时先查版本和换行差异，再决定是否登记新快照。第二步只检查结构，答案抽取和评分需在评测工具内验证。
