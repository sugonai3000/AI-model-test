# ACB 侧 agentic 源码副本

取自集群 `bastion:/public/home/USER/xyzbench-master/aiclusterbench/benchmarks/end_to_end/`
（2026-10-31 版，2026-11-11 经 E-Shell 通道 base64 分块拉取，字节数与远端 `wc -c` 逐一核对一致）。

| 文件 | 行数 | 原始路径 |
|---|---|---|
| `hf_cache.py` | 388 | `common/datasets/hf_cache.py` |
| `agentic_corpus.py` | 187 | `common/datasets/agentic_corpus.py` |
| `agentic_parser.py` | 625 | `inference_perf/agentic_parser.py` |
| `modes.py` | 172 | `inference_perf/modes.py` |

## 为什么放这里

`hf_cache.py` 只有 stdlib 顶层依赖（`datasets` 是惰性 import，只在 bake/verify 时用），
所以可以脱离 aiclusterbench 包独立跑：

```bash
$VENV/bin/python assets/acb-src/hf_cache.py bake \
    --hf-home /data/hf/agentic-hf-cache \
    --repo semianalysisai/cc-traces-weka-062126-256k --expect-rows 393
```

`agentic_assets.sh --bake` 和 `agentic_setup.sh --bake` 都会优先在这里找它，
找不到才去翻 aiclusterbench 安装目录。

`agentic_parser.py` 与 `modes.py` 是**只读参考**，说明 ACB 怎么拼 aiperf 命令、
怎么把 aiperf 导出映射成 ACB 的指标字段。它们依赖 aiclusterbench 包内其他模块，不要单独执行。

## 与上游的差异

无改动。上游升级后这三个文件可能已变，届时以集群上的版本为准，别拿这份当准绳。
