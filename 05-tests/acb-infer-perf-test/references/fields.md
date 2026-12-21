# 配置项说明

## 一、`cases.yaml` 的 `target` 段

所有压测脚本共用这一段，改完 `cases.yaml` 后，`smoke.yaml` / `knee.yaml` 的 `target` 要同步改（三份保持一致）。

| 字段 | 填什么 |
| --- | --- |
| `api_url` | 服务对外统一入口，形如 `http://<VIP 或域名>:<端口>/v1`。PD 分离时指 router，不要指某个引擎实例的 IP |
| `model` | `curl <api_url 去掉 /v1>/models` 返回的 `id`，原样照抄 |
| `tokenizer_path` | 共享盘上 tokenizer 副本目录的绝对路径，目录内需齐 6 个文件（见第三节） |
| `inferencex_path` | `<inferenceX 仓库>/infx/bench_serving/_acb_bench_serving.py` 的绝对路径；壳必须与官方 `benchmark_serving.py` 同目录。首选 skill 自带离线副本 `<WORK_ROOT>/inferencex/infx/bench_serving/_acb_bench_serving.py`；都没有时从已跑通机器**整目录**拷 `infx/`（含 bench_serving 全套，不要单拷文件），见 SKILL.md 第 2 步 ② |
| `infer_backend` | `openai-chat`（chat 协议）；纯 completion 服务改 `openai` |
| `infer_endpoint` | `/chat/completions`，与 `infer_backend` 配对 |
| `api_key` | 服务无鉴权填 `EMPTY` |
| `skip_api_check` | 正式测试填 `false`，让脚本先探活 |
| `metrics_url` | 任一**引擎**实例的 Prometheus 地址，形如 `http://<引擎IP>:<端口>/metrics`。需引擎启动时开启指标（sglang 用 `--enable-metrics`，端点与业务端口同为 8000） |

`metrics_url` 必须显式给：ACB 会按 `api_url` 推导 `http://<router>:9922/metrics`，而 router 通常没有这个路由。

## 二、`run` 段与用例段

| 字段 | 含义 |
| --- | --- |
| `run.output_root` | 产物根目录，建议用共享盘绝对路径，每用例自动建子目录 |
| `run.concurrency` | 全局并发阶梯，如 `[1,2,4,8,16,32,...]` |
| `run.num_prompts_per_conc` | 每档请求数系数，固定 10（每档请求数 = 并发 × 10） |
| `run.metric_percentiles` | `[90, 99]`，方案要求 P90 与 P99 |
| `run.save_raw_perf_details` | `true`，报告的数据源 |
| `run.server_metrics` | `true`，采 KV 水位等引擎指标 |
| 用例 `isl` / `osl` | 输入/输出 token 长度，`isl` 是列表 |
| 用例 `prefix` | `0` = 无共享前缀 |
| 用例 `concurrency` | 覆盖全局阶梯，长上下文用例必须收窄 |
| 用例 `ttft_p90_ms` / `tpot_p90_ms` | 该用例的 SLO 门槛 |

## 三、tokenizer 副本

引擎读容器内挂载的模型目录；压测端只需要 tokenizer 把 prompt 精确切到指定 token 数，两者不是同一个东西。

必备 6 个文件：

```
tokenizer.json
tokenizer_config.json
config.json
configuration.json
generation_config.json
chat_template.jinja
```

`config.json` 不能缺：transformers 5.x 拿到没有 `config.json` 的绝对路径时，会把它当 HF repo id 解析并报错。

拷法：

```bash
POD=<decode-pod>
MODEL_DIR=<容器内模型目录>

kubectl exec $POD -- ls $MODEL_DIR | grep -iE 'token|config|template'
mkdir -p <共享盘目录>/tokenizer
for f in tokenizer.json tokenizer_config.json config.json \
         configuration.json generation_config.json chat_template.jinja; do
  kubectl cp $POD:$MODEL_DIR/$f <共享盘目录>/tokenizer/$f
done
```

换模型时这一处必改：新模型词表与 chat template 都可能不同，沿用旧 tokenizer 会让 `--random-input-len` 切出的实际 token 数与设定不符，ISL 失真后并发边界与吞吐全部作废。

## 四、脚本环境变量

| 变量 | 谁读 | 填什么 |
| --- | --- | --- |
| `WORK_ROOT` | `run_retest.sh` / `read_results.py` / `audit_perf.py` | 工作根目录（放 `configs_*`、`outputs/`、`logs/` 的地方）。不设则取当前目录 |
| `ACB` | `run_retest.sh` | acb 可执行文件路径，默认 `acb`（依赖 PATH） |
| `OUT_DIR` | `read_results.py` | 复测产物目录，默认 `$WORK_ROOT/outputs/retest2` |
| `SLO_TPOT` | `read_results.py` | TPOT 门槛（ms），默认 30 |
| `PY` | `env_setup.sh` | 解释器，默认 `python3` |
| `OFFLINE_WHL` | `env_setup.sh` | 离线 whl 目录，命中则不走网络 |
| `PROXY` | `env_setup.sh` | 容器内无 DNS 时在线安装用的代理 |
| `PYTHONPATH` | acb 本体 | 指向 aiclusterbench 源码目录 |

`gen_config.py` / `run_perf.sh` / `summarize.py` 不需要额外变量：前者读 `--cases`，后者在自身目录下用相对路径。

## 五、改完自检

```bash
grep -rnE "https?://|/public/|/model/|tokenizer_path|metrics_url" \
     --include="*.py" --include="*.sh" --include="*.yaml" . | grep -v __pycache__
```

逐条确认：凡是还带着旧地址、旧用户目录、旧模型名的行，都要换成新值。
