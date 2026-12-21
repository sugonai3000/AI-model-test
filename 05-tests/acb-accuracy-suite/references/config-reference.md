# acb 精度配置与 CLI 参考

来源：`aiclusterbench` 源码（`cli/commands/exec_cmd.py`、`benchmarks/end_to_end/inference_acc/accuracy_benchmark.py`、`dataset_map.py`）。版本 0.6.x。

## CLI

```
acb=aiclusterbench.cli.main:main        # console_scripts 入口

acb exec -b inference_acc -c <config.yaml> -o <outdir> --run-id <id>    # 一次性下发
acb run --config <config.yaml>                                        # 由 config 自己决定输出
acb list                                                             # 列出可用 benchmark
acb --version                                                        # 0.6.x
```

`-b` 是 benchmark 名（`inference_acc` / `inference_perf` / `inference_stability`），不是数据集名。

装不上 console script 或 shebang 指向的解释器缺依赖时：

```bash
python3 -c "from aiclusterbench.cli.main import main; main()" exec -b inference_acc -c x.yaml
```

## YAML 顶层

```yaml
output_dir: /abs/path/out          # 必填，结果落这里
docker:      {skip: true}          # 容器外跑就 skip
ansible:     {enable: false}
monitor:     {enable: false}
aiclusterbench:
  vendor: cpu                      # 精度后端用 cpu（不是 nvidia）
  backend: evalscope               # 精度 = evalscope；DeepSWE = deepswe
  inference:
    api_url: http://host:port/v1
    model: glm5.3-fp8
    api_key: EMPTY                 # 无鉴权也必须有这个键
    skip_api_check: false          # true 会跳过下发前的 /models 探测，不建议
  benchmarks:
    - name: inference_acc
      ...
```

DeepSWE 的差异：`vendor: nvidia`、`backend: deepswe`、`inference` 里多一个 `save_raw_acc_details: true`，且 `api_url` 用容器内的 `http://local-vllm:<port>/v1`（靠 `--add-host` 指到宿主）。

## benchmark 段（`inference_acc`）

| 字段 | 默认 | 说明 |
| --- | --- | --- |
| `dataset` | 必填 | pack 名：`gsm8k` / `mmlu_pro` / `gpqa_diamond` / `bfcl_v3` … |
| `dataset_path` | `/workspace/datasets` | 离线 pack 父目录，容器外跑必须显式给 |
| `limit` | 无 | 抽样条数，冒烟用；写在这里而不是命令行 |
| `max_tokens` | 32000 | 生成上限。MMLU-Pro 要给到 128000 |
| `temperature` | 0.0 | 0 是 greedy；MMLU-Pro 必须给 1.0 |
| `eval_batch_size` | 8 | evalscope 侧并发 |
| `seed` | 42 | 采样种子 |
| `request_timeout` | 无 | **单请求**超时（秒） |
| `judge_strategy` | `rule` | `rule` / `llm` / `auto` |
| `repeats` | 1 | 每样本重复次数 |
| `confidence_level` | 0.99 | 结果里 CI 的置信水平 |
| `model_id` | 同 `model` | served id 与模型路径不同时用 |
| `dataset_args` | 无 | 按数据集给 evalscope 的 extra_params |
| `baseline_accuracy` / `baseline_num_samples` | 无 | 给了就做对齐校验 |
| `generation_config` | 无 | 透传给 evalscope `GenerateConfig` |
| `work_dir` | `output_dir/evalscope` | evalscope 工作目录，报告落这里 |

**`request_timeout` ≠ `timeout`。** 前者是单请求超时（HTTP 层），后者是整轮子进程预算。MMLU 那次把 `request_timeout` 设 1800、`timeout` 交给 runner 默认，才避免"单题慢拖垮整轮"。

### `generation_config` 可透传的字段

`top_p` / `top_k` / `do_sample` / `stop_seqs` / `frequency_penalty` / `presence_penalty` / `repetition_penalty` / `stream` / `retries` / `retry_interval` / `timeout` / `extra_body` / `extra_headers`。

`extra_body` 原样进 OpenAI 请求体，`chat_template_kwargs.enable_thinking` / `reasoning_effort` 就靠它传给服务端。

### DeepSWE 专属字段（`backend: deepswe`）

| 字段 | 说明 |
| --- | --- |
| `dataset` | 固定 `deep_swe_agentic` |
| `deep_swe_path` | 题目根目录（其下每个子目录一道题） |
| `task_concurrency` | 并发题数，现取 4（2026-11 基线是 c=2，改并发后与基线对比需注明） |
| `agent` | `mini-swe-agent` |
| `offline_agent` | `true`，配合离线 agent 资源镜像 |
| `offline_agent_asset_image` | `aiclusterbench/deepswe-agent-assets:py312-...` |
| `task_timeout_seconds` | 单题超时，10800 |
| `timeout` | 整轮预算，691200 |
| `pier_args` | 透传给 pier，通常 `[]` |

## 结果 JSON 形状（evalscope 类）

```json
{
  "version": "...", "timestamp": "...", "vendor": "cpu",
  "benchmarks": [{
    "status": "success",
    "duration": 742.2,
    "performance": {
      "accuracy": 0.9735, "accuracy_pct": 97.35, "num_samples": 1319,
      "ci99_lower": 0.9621, "ci99_upper": 0.9849,
      "subsets": [{"name": "main", "score": 0.9735}]
    }
  }]
}
```

判成败看 `benchmarks[0].status`；**进程 rc 不能作为判据**（benchmark 失败仍可能返回 0）。

## evalscope 报告形状（MMLU-Pro 取分处）

路径：`<work_dir>/<ts>/reports/<model>/<dataset>.json`

```json
{ "name": "glm5.3-fp8@mmlu_pro", "dataset_name": "mmlu_pro",
  "model_name": "glm5.3-fp8", "score": 0.8781, "num": 12032,
  "metrics": [...], "perf_metrics": {...} }
```

`score` 是总分，`metrics` 里有按类目的细分。取总分只用 `score`。
