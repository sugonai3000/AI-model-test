# agentic 参考基线（2026-10-31 实跑，唯一一次跑通的完整记录）

本文件里的每个数字都来自 `assets/agentic-kit/results/` 的原始产物，
不是估算。用途有两个：**新环境搭好后拿它对照**，以及**写结论时知道什么算正常**。

## 一、被测面与环境

| 项 | 值 |
|---|---|
| 服务 | `glm5.3-fp8` @ `http://1.2.3.4:9922/v1`，`/v1/chat/completions`，streaming |
| engine metrics | `http://1.2.3.4:8000/metrics`，采样 2 s |
| 压测机 | Hygon C86-4G/H（OPN:7448），192 逻辑核 / 96 物理核，755.1 GiB，`vendor=cpu`（无 GPU 可见） |
| 系统 | Ubuntu 22.04.5 / kernel 6.6.145-10.sl26 / Python 3.12.12 |
| acb | `0.6.0`，`operator=inference_perf`，`backend=inferencex`，`perf_mode=agentic` |
| 语料 | `semianalysis_cc_traces_weka_062126_256k`，393 行，`--num-dataset-entries 393` |
| 固定参数 | `--random-seed 42`、`--slice-duration 1.0`、`--trace-idle-gap-cap-seconds 300`、`--max-context-length 131072` |

## 二、两次跑的关系

| | 冒烟 `TC-6.2-05S` | 正式 `TC-6.2-05` |
|---|---|---|
| 时间 | 2026-10-31 15:00 → 15:07 | 16:10 → 19:27 |
| 时长 / 并发 | 300 s × c=1 | 1800 s × c∈{1,2,4,8,16,32} |
| `warmup_requests_per_lane` | 2 | 10 |
| `warmup_grace_period` | 600 | 1800 |
| `failed_request_threshold` | 0.05 | 0.01 |
| 实测总耗时 | 6 min | **11838 s ≈ 3 h 17 min** |
| 完成请求 | 15 | 2674（六档合计） |

⚠️ 正式跑一档 1800 s，六档排下来就是 **3 小时以上**，排计划时按 3.5 h 留余量，
别按「一档 30 分钟 × 6」去估。

## 三、正式跑六档原始指标

| c | completed | failed | out_tps | mean_ttft | p90_ttft | p99_ttft | mean_tpot | p90_tpot | p90_e2el | cache_hit |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | 78 | 0 | 49.7 | 1671 | 3296 | 6751 | 21.1 | 26.6 | 68473 | 0.93 |
| 2 | 137 | 0 | 53.3 | 1393 | 2077 | 4134 | 20.2 | 26.7 | 34749 | 1.00 |
| 4 | 219 | 0 | 80.2 | 1741 | 2932 | 6583 | 22.2 | 27.9 | 37843 | 1.00 |
| 8 | 378 | 1 | 160.1 | 1831 | 4103 | 6955 | 24.4 | 31.4 | 44811 | 1.00 |
| 16 | 679 | 0 | 234.9 | 1912 | 4205 | 8113 | 27.7 | 35.9 | 39344 | 1.00 |
| 32 | 1183 | 0 | 361.9 | 4476 | **12018** | 23787 | 0.7 ⚠ | **40.3** | 46182 | 0.90 |

（延迟单位 ms；`out_tps` = `output_throughput`，token/s；`cache_hit` = `theoretical_cache_hit_rate`）

按 SLO（p90 TTFT ≤ 10000 ms、p90 TPOT ≤ 30 ms）看：**c=16 是最后一档双达标，c=32 两项同时破线**。
`submission_valid` 六档全为 `true`，`submission_invalid_reasons` 全为 `null`。

### 怎么用这张表

- **`out_tps` 随并发单调涨、p90 TTFT 在 c=32 跳一档** → 这是 prefill 侧排队累积的典型形状；
  判定「可用并发上限 16」靠的就是这个跳变，不是靠吞吐拐点。
- **`cache_hit` 在 0.90–1.00 之间** 属正常。trace 回放天然大量复用前缀，
  这个值接近 1 不代表「服务命中率高」，它是**理论上限**，跟真实流量不是一回事，别写进对外结论。
- **c=8 那 1 个 `failed_requests`** 在 0.01 阈值内（1/378 ≈ 0.26%），该档有效。
  但如果 `failed / completed` 超过阈值，整档作废重跑，不要四舍五入。

## 四、两个会读错的坑（实测踩到）

### 1. TPOT 的分位标签是反的

`p99_tpot_ms` **不是尾部最差值**，是全表最乐观值。证据（冒烟档）：

```
p90_tpot_ms = 25.508
p99_tpot_ms = 11.356     ← 比 p90 还小
```

因为 TPOT 由 `output_token_throughput_per_user` 取倒数推出，**分位方向反了一次**：
TPOT p99 = 1000 / (per-user 吞吐 p99)，而吞吐越高 TPOT 越小。所以：

- 判 SLO 只用 `p90_tpot_ms` 和 `mean_tpot_ms`，**不要引用 `p99_tpot_ms`**；
- 报告里出现「p99 TPOT 11 ms」这种比均值还漂亮的数，一定是分位读反了。

### 2. `mean_tpot_ms` 会被离群值压塌

c=32 档 `mean_tpot_ms = 0.7`，而同档 `p90_tpot_ms = 40.3`。
真因是少数请求只吐了 1–2 个 token，per-user 吞吐被算成极大值，取倒数后把均值拽向 0。
所以：

- `mean_tpot < 5 ms` 且 `p90_tpot > 30 ms` 这种组合 = **均值已失效**，以 p90 为准；
- 别拿 `mean_tpot` 单独下结论，两个一起看。

### 3. 冒烟的 `submission_valid` 必然是 `false`

冒烟档导出：`submission_valid: False`，`submission_invalid_reasons: ["unsafe_override"]`。

这不是故障：`duration_seconds: 300 < 900` 的硬下限，ACB 会自动补 `--unsafe-override`，
aiperf 就把它记成无效提交。**冒烟只看 `completed > 0` + 产物落盘，不看 `submission_valid`。**
理由串是 `unsafe_override`，不是 `duration_below_floor`——按后者去搜会搜不到。

## 五、对照用的判据

新环境跑冒烟，把下面几项和参考值比，差太远就说明环境或语料没对上：

| 指标 | 参考值（300 s / c=1） | 差太多的含义 |
|---|---|---|
| `completed` | 15 | 明显偏少 → 语料没读全、`num-dataset-entries` 不对，或服务太慢 |
| `theoretical_cache_hit_rate` | 0.97 | 偏离 → 语料/seed 变了，横向不可比 |
| `output_throughput` | 37.9 token/s | 差一个量级 → 看是不是接到了别的模型或 batch 配置 |
| `mean_ttft_ms` | 1415 | 数倍差异 → 服务端 prefill 配置或硬件不同，先确认 |
| `failed_requests` | 0 | 非 0 → 先查 tokenizer / max-context 是否和服务端一致 |
