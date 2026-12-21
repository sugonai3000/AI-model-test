# 执行细节

## 一、拐点取点公式

主阶梯只能回答「哪个 2ⁿ 档过了」。方案要求在最大值附近细化，取法固定：

```
区间 = [最后一个达标 2ⁿ 档, 第一个不达标 2ⁿ 档]
步长 = 区间宽度 ÷ 4
点位 = 区间起点 + 步长 × {1, 2, 3}
```

示例：区间 16 → 32（宽 16），步长 4，测 20 / 24 / 28；区间 4 → 8（宽 4），步长 1，测 5 / 6 / 7。

把点位写进 `knee.yaml` 对应用例的 `concurrency`，`knee.yaml` 的 `output_root` 与主跑分开，避免覆盖。

## 二、复测 seed 规则

`benchmark_serving.py` 在不传 `--seed` 时固定 `seed=0` 且每次运行重新播种，
于是每档的 prompt 都从同一随机序列的前 N 条开始，后一档必然命中前一档的前缀。

`gen_retest.py` 为每个 (用例, 并发档) 派生唯一 seed：

```python
seed = 900000 + 用例号 × 1000 + 并发 × 10      # TC-6.2-03, c=5 → 903050
```

该值经 `model_profile.seed` 透传成 `--seed 903050`。复测计划的写法：

```bash
python3 gen_retest.py --plan "TC-6.2-03=5,6,7,8"
python3 gen_retest.py --plan "TC-6.2-03=5,6,7,8; TC-6.2-02=24,28,32; TC-6.2-04=4,5"
python3 gen_retest.py --plan "TC-6.2-03=1" --smoke     # 2 请求，验 seed 通道
```

生成后先跑冒烟档，确认 `results_*.json` 里 `num_prompts` 与配置一致，再下发全量。

## 三、产物结构

```
<WORK_ROOT>/
├─ cases.yaml  smoke.yaml  knee.yaml
├─ configs_gen/            gen_config.py 生成，每用例一份 + manifest.tsv
├─ configs_retest/         gen_retest.py 生成，每档一份 + manifest.tsv
├─ outputs/
│  ├─ perf/<case>/details/inferencex/performance_standard/
│  │     standard_isl1024_osl1024_p0_c8.json               结果
│  │     standard_isl1024_osl1024_p0_c8.json.log           压测工具原生日志
│  │     standard_isl1024_osl1024_p0_c8.json.metrics.json  该档监控
│  ├─ knee/                拐点细化（独立 root）
│  ├─ retest2/<case>_c<N>/ 复测，每档一个目录
│  ├─ report_<tag>.md      summarize.py 生成的报告
│  └─ results_<日期>.json  全部档位结构化汇总
└─ logs/
   ├─ <case>_<tag>.log        打屏原样（含 \r 进度条）
   ├─ <case>_<tag>.clean.log  同上，\r 换行，可 grep
   ├─ run_index_<tag>.tsv     用例 / 日志 / 退出码 / 耗时
   ├─ audit_rows.tsv          逐档明细 + 校验列
   └─ audit_issues.txt        校验问题清单（应为 NO_ISSUES）
```

## 四、agentic 场景（可选）

agentic 用多轮 trace 回放，压测后端是 **aiperf** 而不是 inferencex，前置物和失败模式都不同，
**完整内容见 `agentic.md`**。这里只留最容易踩的三条：

- 语料是两段：`hub/` 原始快照 + `datasets/` 预处理缓存。后者必须由**将来读它的那个解释器** bake，
  直接拷别的机器上现成的缓存可能「能加载但字段被拍平」；
- 无外网机器设 `corpus_offline: always`，否则每档开跑前白等 ~85 s 去试探 Hub；
- `duration_seconds < 900`（场景硬下限）必须同时给 `allow_short_duration: true`，只用于冒烟。
  此时导出里 `submission_valid: false` + `["unsafe_override"]` 属预期，是真故障之外的正常现象。

语料现成：`bash agentic_assets.sh --untar /data/hf --bake --python $VENV/bin/python`
（包在 `D:/sugon/_assets/acb-agentic/`，95 MB；Windows 上解不了，软链建不出来）。

自检一条命令：

```bash
bash agentic_setup.sh --check --aiperf /data/aiperf-venv/bin/aiperf \
  --hf-home /data/hf/agentic-hf-cache --tokenizer /data/tokenizer
# 缺缓存加 --bake
```

agentic 不参与定长阶梯的复测，也不出「最大达标并发」；
结论是各并发档在固定时长窗口下的吞吐与延迟分布，先过 `submission_valid` 门再用数。

## 五、现场处置

| 情况 | 处理 |
| --- | --- |
| 跑完没有 results JSON，日志只有 `No results to save` | 配置里 `vendor` 必须是 `cpu`（纯 API 压测不需要设备采集） |
| `ImportError: attempted relative import with no known parent package` | `inferencex_path` 指向 `_acb_bench_serving.py`，不是官方 `benchmark_serving.py` |
| `ModuleNotFoundError: infx` / `No module named 'infx.bench_serving'` | inferenceX 仓库未就位：首选用 skill 自带离线副本（`scripts/inferencex/infx/`，随第 1 步铺工作区一起拷走），否则从已跑通环境整目录拷 `infx/`，见 SKILL.md 第 2 步 ②；壳只做加载，不带真身 |
| `ModuleNotFoundError: colorlog` | `bash env_setup.sh`；colorlog 是 logger 的硬 import，缺了所有 acb 子命令都起不来 |
| `pip install` 报 PermissionError / RECORD | 加 `--target <site-packages>`，镜像里部分 dist-info 属主不对 |
| metrics 一直 `unavailable` | `metrics_url` 指到引擎端口，并确认引擎开了 `--enable-metrics` |
| 长上下文档全部超时 | 该用例 `concurrency` 收窄（64K 从 64 起、128K 从 32 起），跑通再加 |
| 某档 `success_rate < 1` | 判该档无效；查是 OOM 还是 SLO 超时，降并发重跑，不要四舍五入放行 |
| agentic 报 `aiperf: cannot execute` / `No module named 'datasets'` | venv 的解释器软链断了，或建 venv 时漏装 datasets —— 见 `agentic.md` 第七节 |
| agentic 跑几分钟后 `OfflineModeIsEnabled` | 语料只有 `hub/` 快照、没有 `datasets/` 缓存；用将来读它的解释器跑 `hf_cache.py bake` |
| agentic `submission_valid: false` 且含 `duration_below_floor` | `duration_seconds < 900` 没给 `allow_short_duration`，冒烟场景属预期 |

## 六、跑完必看的三个数

1. `audit_issues.txt` 是否为 `NO_ISSUES`；
2. 每个场景「达标档 → 首破档」是否相邻且单调（不单调说明有档位被打爆或被打断，需补跑）；
3. 各档 `num_prompts` 与实际完成数是否相等（不等就是中途有请求失败）。
