# 共享前缀复核

离线测试使用本地构造的 byte-level BPE。早期生成器在每段开头固定添加空格，导致随机后缀首 token 相同，第二条样本无法通过前缀检查。当前生成器会变化开头并重新编码检查。用 128 和 256 token 交替生成四条，比例 0.9 时全组公共前缀应为 115，重复运行相同种子时文件摘要应一致。

执行主文档 pc90 示例后，在同一环境复核原文。

命令从解压后的 Skill 根目录执行。使用仓库源码时把 scripts/inspect_jsonl.py 换成 ../inspect_jsonl.py。

~~~bash
python scripts/inspect_jsonl.py ./pc90/samples.jsonl --fields prompt --expected 4 --text prompt --tokenizer /models/local --length 65536
~~~

核对 shared_tokens 为 58982、duplicate_rows 为 0。单条样本无法验证跨请求共享。服务端加模板后需另测实际长度和缓存命中率。若实际权重分词器无法稳定往返，保留参数和首个错误，避免静默降低长度要求。
