#!/usr/bin/env bash
# =============================================================================
# vllm bench serve 并发梯度压测脚本 (对齐《AI算力平台测试方案》推理部分)
#
# 最小改动点:
#   1. 指标改为 mean + P90, 并增加 Requests/s / Input TPS / 成功率
#   2. summary 列对齐方案 6.1.4
#   3. 新增 TTFT_ANCHOR_MS / TPOT_ANCHOR_MS 与 "是否满足锚定值" 判定
#   4. 新增 NUM_PROMPTS 覆盖, 用于按时长控制请求数
#   5. 新增 REPEAT, 每档重复次数(方案要求关键性能 >= 3)
#
# 用法:
#   bash run_vllm_bench.sh
#   DRY_RUN=1 bash run_vllm_bench.sh
#
#   单并发档(方案里最大稳定并发验证):
#   CONCURRENCY_START=64 CONCURRENCY_END=64 CONCURRENCY_STEP=1 \
#   NUM_PROMPTS=20000 TTFT_ANCHOR_MS=5000 TPOT_ANCHOR_MS=50 \
#   REPEAT=3 bash run_vllm_bench.sh
#
#   并发1基准:
#   CONCURRENCY_START=1 CONCURRENCY_END=1 CONCURRENCY_STEP=1 \
#   NUM_PROMPTS=200 bash run_vllm_bench.sh
#
# 可覆盖环境变量:
#   VLLM_BIN BASE_URL ENDPOINT BACKEND MODEL
#   CONCURRENCY_START CONCURRENCY_STEP CONCURRENCY_END PROMPT_MULTIPLIER NUM_PROMPTS
#   RANDOM_INPUT_LEN RANDOM_PREFIX_LEN RANDOM_OUTPUT_LEN SEED NUM_WARMUPS TEMPERATURE
#   METRIC_PERCENTILES PERCENTILE_METRICS
#   TTFT_ANCHOR_MS TPOT_ANCHOR_MS SUCCESS_RATE_MIN REPEAT
#   OUT_ROOT RUN_NAME MIRROR_LOG SLEEP_BETWEEN ROUND_TIMEOUT PYTHONUNBUFFERED
# =============================================================================

set -uo pipefail

# ------------------------------ 服务与模型 ------------------------------
VLLM_BIN="${VLLM_BIN:-vllm}"
BASE_URL="${BASE_URL:-http://127.0.0.1:8000}"
ENDPOINT="${ENDPOINT:-/v1/completions}"
BACKEND="${BACKEND:-vllm}"
MODEL="${MODEL:-/path/to/model}"

# ------------------------------ 并发梯度 ------------------------------
CONCURRENCY_START="${CONCURRENCY_START:-120}"
CONCURRENCY_STEP="${CONCURRENCY_STEP:-20}"
CONCURRENCY_END="${CONCURRENCY_END:-300}"
# 每轮总请求数 = 并发数 x PROMPT_MULTIPLIER
PROMPT_MULTIPLIER="${PROMPT_MULTIPLIER:-5}"
# >0 时直接指定本轮总请求数, 覆盖 并发数 x PROMPT_MULTIPLIER
NUM_PROMPTS="${NUM_PROMPTS:-0}"

# ------------------------------ 锚定值与判定 ------------------------------
# 方案 6.1.3: TTFT P90 <= 锚定值, TPOT P90 <= 锚定值, 成功率 >= 99.5%
TTFT_ANCHOR_MS="${TTFT_ANCHOR_MS:-0}"        # >0 参与判定, 0 表示不判定
TPOT_ANCHOR_MS="${TPOT_ANCHOR_MS:-0}"        # >0 参与判定, 0 表示不判定
SUCCESS_RATE_MIN="${SUCCESS_RATE_MIN:-99.5}"

# ------------------------------ 重复次数 ------------------------------
REPEAT="${REPEAT:-1}"    # 每档重复次数, 方案要求关键性能 >= 3

# ------------------------------ 数据集参数 ------------------------------
RANDOM_INPUT_LEN="${RANDOM_INPUT_LEN:-6553}"
RANDOM_PREFIX_LEN="${RANDOM_PREFIX_LEN:-26214}"
RANDOM_OUTPUT_LEN="${RANDOM_OUTPUT_LEN:-4096}"
SEED="${SEED:-10801}"
NUM_WARMUPS="${NUM_WARMUPS:-2}"
TEMPERATURE="${TEMPERATURE:-0}"
# 方案要求 P90, 因此必须包含 90
METRIC_PERCENTILES="${METRIC_PERCENTILES:-50,75,90,95,99}"
PERCENTILE_METRICS="${PERCENTILE_METRICS:-ttft,tpot,itl,e2el}"

# ------------------------------ 运行控制 ------------------------------
MIRROR_LOG="${MIRROR_LOG:-1}"
SLEEP_BETWEEN="${SLEEP_BETWEEN:-30}"
ROUND_TIMEOUT="${ROUND_TIMEOUT:-0}"
DRY_RUN="${DRY_RUN:-0}"
export PYTHONUNBUFFERED="${PYTHONUNBUFFERED:-1}"

EXTRA_ARGS=("$@")

# ------------------------------ 目录准备 ------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
OUT_ROOT="${OUT_ROOT:-$SCRIPT_DIR/bench_results}"
RUN_NAME="${RUN_NAME:-$(date +%Y%m%d_%H%M%S)}"
RUN_DIR="$OUT_ROOT/$RUN_NAME"
LOG_DIR="$RUN_DIR/logs"
RESULT_DIR="$RUN_DIR/results"
ALL_LOG="$RUN_DIR/all_rounds.log"
CMD_FILE="$RUN_DIR/commands.txt"
SUMMARY_TSV="$RUN_DIR/summary.tsv"
SUMMARY_MD="$RUN_DIR/summary.md"
RUN_INFO="$RUN_DIR/run_info.txt"

# ------------------------------ 参数校验 ------------------------------
if ! [[ "$CONCURRENCY_START" =~ ^[0-9]+$ && "$CONCURRENCY_STEP" =~ ^[0-9]+$ && "$CONCURRENCY_END" =~ ^[0-9]+$ ]]; then
  echo "错误: CONCURRENCY_START / CONCURRENCY_STEP / CONCURRENCY_END 必须为非负整数" >&2
  exit 2
fi
if (( CONCURRENCY_START <= 0 )); then
  echo "错误: CONCURRENCY_START 必须大于 0" >&2
  exit 2
fi
if (( CONCURRENCY_STEP <= 0 )); then
  echo "错误: CONCURRENCY_STEP 必须大于 0" >&2
  exit 2
fi
if (( CONCURRENCY_END < CONCURRENCY_START )); then
  echo "错误: CONCURRENCY_END ($CONCURRENCY_END) 不能小于 CONCURRENCY_START ($CONCURRENCY_START)" >&2
  exit 2
fi
if (( PROMPT_MULTIPLIER <= 0 )); then
  echo "错误: PROMPT_MULTIPLIER 必须大于 0" >&2
  exit 2
fi
if (( NUM_PROMPTS < 0 )); then
  echo "错误: NUM_PROMPTS 不能为负数" >&2
  exit 2
fi
if (( REPEAT <= 0 )); then
  echo "错误: REPEAT 必须大于 0" >&2
  exit 2
fi
if ! command -v "$VLLM_BIN" >/dev/null 2>&1; then
  echo "警告: 找不到可执行命令 '$VLLM_BIN', 请确认已激活 vllm 环境或设置 VLLM_BIN" >&2
fi

mkdir -p "$LOG_DIR" "$RESULT_DIR"
: > "$CMD_FILE"
: > "$ALL_LOG"

CONCURRENCY_ROUNDS=$(( (CONCURRENCY_END - CONCURRENCY_START) / CONCURRENCY_STEP + 1 ))
TOTAL_ROUNDS=$(( CONCURRENCY_ROUNDS * REPEAT ))

# 单轮超时(可选)
TIMEOUT_CMD=()
if (( ROUND_TIMEOUT > 0 )); then
  if command -v timeout >/dev/null 2>&1; then
    TIMEOUT_CMD=(timeout --kill-after=30s "$ROUND_TIMEOUT")
  else
    echo "警告: 未找到 timeout 命令, ROUND_TIMEOUT=$ROUND_TIMEOUT 将被忽略" >&2
  fi
fi

# ------------------------------ 结果 JSON 指标提取 ------------------------------
# 输出 10 个 \x1f 分隔字段:
# ttft_mean ttft_p90 tpot_mean tpot_p90 ttot_p90_ms
# requests_per_s input_tps output_tps completed num_prompts_json
# 用 \x1f(Unit Separator) 而非 \t, 避免 IFS 把连续空字段合并导致列错位
METRIC_PARSER=""
if command -v jq >/dev/null 2>&1; then
  METRIC_PARSER="jq"
elif command -v python3 >/dev/null 2>&1; then
  METRIC_PARSER="python3"
elif command -v python >/dev/null 2>&1; then
  METRIC_PARSER="python"
fi

JQ_EXTRACT_METRICS='
  def g($k): if (has($k) and .[$k] != null) then (.[$k] | tostring) else "" end;
  def pick($a; $b): (g($a) | if . == "" then g($b) else . end);
  [ pick("mean_ttft_ms"; "avg_ttft_ms"), g("p90_ttft_ms"),
    pick("mean_tpot_ms"; "avg_tpot_ms"), g("p90_tpot_ms"),
    g("p90_e2el_ms"),
    g("request_throughput"), g("input_throughput"), g("output_throughput"),
    g("completed"), g("num_prompts") ] | join("\u001f")'

PY_EXTRACT_METRICS='import json, sys
try:
    with open(sys.argv[1]) as fh:
        data = json.load(fh)
except Exception:
    sys.exit(0)

def pick(*keys):
    for k in keys:
        v = data.get(k)
        if v is not None:
            return str(v)
    return ""

vals = [
    pick("mean_ttft_ms", "avg_ttft_ms"),
    pick("p90_ttft_ms"),
    pick("mean_tpot_ms", "avg_tpot_ms"),
    pick("p90_tpot_ms"),
    pick("p90_e2el_ms"),
    pick("request_throughput"),
    pick("input_throughput"),
    pick("output_throughput"),
    pick("completed"),
    pick("num_prompts"),
]
print("\x1f".join(vals))'

EMPTY_METRICS="$(printf '\x1f\x1f\x1f\x1f\x1f\x1f\x1f\x1f\x1f')"

read_round_metrics() {
  local file="$1" out="" n=0
  if [[ ! -s "$file" ]] || [[ -z "$METRIC_PARSER" ]]; then
    printf '%s\n' "$EMPTY_METRICS"
    return
  fi
  case "$METRIC_PARSER" in
    jq)             out="$(jq -r "$JQ_EXTRACT_METRICS" "$file" 2>/dev/null)" ;;
    python3|python) out="$("$METRIC_PARSER" -c "$PY_EXTRACT_METRICS" "$file" 2>/dev/null)" ;;
    *)              out="" ;;
  esac
  local IFS=$'\x1f'
  local -a parts
  read -ra parts <<< "$out"
  if (( ${#parts[@]} == 10 )); then
    printf '%s\n' "$out"
  else
    printf '%s\n' "$EMPTY_METRICS"
  fi
}

# ------------------------------ 运行信息落盘 ------------------------------
{
  echo "run_dir            : $RUN_DIR"
  echo "started_at         : $(date '+%Y-%m-%d %H:%M:%S')"
  echo "base_url           : $BASE_URL"
  echo "endpoint           : $ENDPOINT"
  echo "backend            : $BACKEND"
  echo "model              : $MODEL"
  echo "concurrency        : $CONCURRENCY_START .. $CONCURRENCY_END (step $CONCURRENCY_STEP, $CONCURRENCY_ROUNDS 档)"
  echo "repeat             : $REPEAT (总轮次 $TOTAL_ROUNDS)"
  echo "num_prompts        : NUM_PROMPTS=$NUM_PROMPTS (>0 覆盖, 否则 并发 x $PROMPT_MULTIPLIER)"
  echo "random_input_len   : $RANDOM_INPUT_LEN"
  echo "random_prefix_len  : $RANDOM_PREFIX_LEN"
  echo "random_output_len  : $RANDOM_OUTPUT_LEN"
  echo "seed               : $SEED"
  echo "num_warmups        : $NUM_WARMUPS"
  echo "temperature        : $TEMPERATURE"
  echo "percentiles        : $METRIC_PERCENTILES ($PERCENTILE_METRICS)"
  echo "ttft_anchor_ms     : $TTFT_ANCHOR_MS (0=不判定)"
  echo "tpot_anchor_ms     : $TPOT_ANCHOR_MS (0=不判定)"
  echo "success_rate_min   : ${SUCCESS_RATE_MIN}%"
  echo "sleep_between      : ${SLEEP_BETWEEN}s"
  echo "round_timeout      : ${ROUND_TIMEOUT}s"
  echo "pythonunbuffered   : $PYTHONUNBUFFERED"
  echo "metric_parser      : ${METRIC_PARSER:-(无, 汇总里指标列为空)}"
  echo "extra_args         : ${EXTRA_ARGS[*]-}"
  echo "host               : $(hostname 2>/dev/null)"
  echo ""
  echo "[方案提醒]"
  echo "  - 单档正式测试应 >=10 分钟, 最大并发档应 >=30 分钟, 用 NUM_PROMPTS 控制"
  echo "  - 关键性能应重复 >=3 次, 用 REPEAT=3"
  echo "  - Prefix Cache / 推测解码 / KV Cache 精度属于服务端启动参数, 请一并记录"
  echo "  - 算力卡利用率 / 单卡 HBM / OOM 需外部监控(npu-smi / Prometheus)采集"
  echo "  - P/D 分离需单独部署并记录 P:D 节点数/卡数、KV 传输时延"
} > "$RUN_INFO"

SUMMARY_HEADER=$'round\tconcurrency\tnum_prompts\tinput_len\toutput_len\texit_code\tstatus\tduration_sec\tttft_anchor_ms\tttft_mean_ms\tttft_p90_ms\ttpot_anchor_ms\ttpot_mean_ms\ttpot_p90_ms\tttot_p90_s\trequests_per_s\tinput_tps\toutput_tps\tsuccess_rate_pct\tmeets_anchor\tresult_json\tlog_file'
printf '%s\n' "$SUMMARY_HEADER" > "$SUMMARY_TSV"

# ------------------------------ 汇总刷新 ------------------------------
render_summary() {
  local phase="${1:-running}"
  local tmp="$RUN_DIR/.summary.md.tmp"
  {
    echo "# vllm bench serve 推理压测汇总 (对齐方案 6.1.4)"
    echo ""
    echo "- 模型: \`$MODEL\`"
    echo "- 结果目录: \`$RUN_DIR\`"
    echo "- 并发: $CONCURRENCY_START -> $CONCURRENCY_END (步长 $CONCURRENCY_STEP, 共 $CONCURRENCY_ROUNDS 档 x REPEAT=$REPEAT)"
    echo "- 输入/输出长度: ${RANDOM_INPUT_LEN} / ${RANDOM_OUTPUT_LEN}"
    echo "- TTFT 锚定: ${TTFT_ANCHOR_MS}ms (0=不判定)"
    echo "- TPOT 锚定: ${TPOT_ANCHOR_MS}ms (0=不判定)"
    echo "- 成功率下限: ${SUCCESS_RATE_MIN}%"
    echo "- 更新时间: $(date '+%Y-%m-%d %H:%M:%S')"
    if [[ "$phase" == "done" ]]; then
      echo "- 状态: 已全部完成 (成功 $ok_rounds / 失败 $fail_rounds / 共 $TOTAL_ROUNDS)"
    else
      echo "- 状态: 进行中 (已完成 $round/$TOTAL_ROUNDS, 成功 $ok_rounds / 失败 $fail_rounds)"
    fi
    echo ""
    echo "| 轮次 | 并发 | 请求数 | 输入 | 输出 | 状态 | 耗时(s) | TTFT锚定 | TTFT均值 | TTFT P90 | TPOT锚定 | TPOT均值 | TPOT P90 | TTOT P90(s) | Requests/s | Input TPS | Output TPS | 成功率(%) | 满足锚定 | 结果JSON |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
    tail -n +2 "$SUMMARY_TSV" 2>/dev/null | awk -F'\t' '{
      printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n",
        $1,$2,$3,$4,$5,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19,$20,$21
    }'
  } > "$tmp" && mv -f "$tmp" "$SUMMARY_MD"
}

echo "=================================================================="
echo " vllm bench serve 推理压测 (对齐方案 6.1.4)"
echo " 并发档    : $CONCURRENCY_ROUNDS (共 $TOTAL_ROUNDS 轮, REPEAT=$REPEAT)"
echo " 请求数    : NUM_PROMPTS=$NUM_PROMPTS (0= 并发 x $PROMPT_MULTIPLIER)"
echo " 输入/输出 : ${RANDOM_INPUT_LEN} / ${RANDOM_OUTPUT_LEN}"
echo " TTFT/TPOT锚定: ${TTFT_ANCHOR_MS}ms / ${TPOT_ANCHOR_MS}ms"
echo " 结果目录  : $RUN_DIR"
echo "=================================================================="
if [[ "$DRY_RUN" == "1" ]]; then
  echo " [DRY RUN] 仅打印命令, 不会真正发起压测"
  echo "=================================================================="
fi

# ------------------------------ 主循环 ------------------------------
round=0
ok_rounds=0
fail_rounds=0
failed_list=()

render_summary running

for (( c = CONCURRENCY_START; c <= CONCURRENCY_END; c += CONCURRENCY_STEP )); do
  for (( rep = 1; rep <= REPEAT; rep++ )); do
    round=$(( round + 1 ))

    if (( NUM_PROMPTS > 0 )); then
      num_prompts=$NUM_PROMPTS
    else
      num_prompts=$(( c * PROMPT_MULTIPLIER ))
    fi

    tag="c${c}_n${num_prompts}_r${rep}"
    ts="$(date +%Y%m%d_%H%M%S)"
    log_file="$LOG_DIR/${tag}_${ts}.log"
    result_file="$RESULT_DIR/vllm_bench_${tag}_${ts}.json"

    cmd=( "$VLLM_BIN" bench serve
          --backend "$BACKEND"
          --endpoint "$ENDPOINT"
          --base-url "$BASE_URL"
          --model "$MODEL"
          --trust-remote-code
          --ignore-eos
          --dataset-name random
          --random-input-len "$RANDOM_INPUT_LEN"
          --random-prefix-len "$RANDOM_PREFIX_LEN"
          --random-output-len "$RANDOM_OUTPUT_LEN"
          --max-concurrency "$c"
          --num-prompts "$num_prompts"
          --seed "$SEED"
          --num-warmups "$NUM_WARMUPS"
          --temperature "$TEMPERATURE"
          --metric-percentiles "$METRIC_PERCENTILES"
          --percentile-metrics "$PERCENTILE_METRICS"
          --save-result
          --result-dir "$RESULT_DIR"
          --result-filename "$(basename "$result_file")" )
    if (( ${#EXTRA_ARGS[@]} > 0 )); then
      cmd+=( "${EXTRA_ARGS[@]}" )
    fi

    start_h="$(date '+%Y-%m-%d %H:%M:%S')"
    start_ts="$(date +%s)"

    echo ""
    echo "------------------------------------------------------------------"
    echo "[轮次 $round/$TOTAL_ROUNDS] 并发=$c 请求数=$num_prompts 重复=$rep/$REPEAT 开始=$start_h"
    echo "------------------------------------------------------------------"

    {
      echo "=============================================================="
      echo " round       : $round / $TOTAL_ROUNDS (rep $rep / $REPEAT)"
      echo " concurrency : $c"
      echo " num_prompts : $num_prompts"
      echo " input_len   : $RANDOM_INPUT_LEN"
      echo " output_len  : $RANDOM_OUTPUT_LEN"
      echo " start_time  : $start_h"
      echo " log_file    : $log_file"
      echo " result_json : $result_file"
      echo " command     : ${cmd[*]}"
      echo "=============================================================="
    } >> "$log_file"

    {
      echo "===== round $round conc=$c rep=$rep num_prompts=$num_prompts start=$start_h ====="
    } >> "$ALL_LOG"

    printf '%q ' "${cmd[@]}" >> "$CMD_FILE"
    echo >> "$CMD_FILE"

    if [[ "$DRY_RUN" == "1" ]]; then
      echo "[dry-run] ${cmd[*]}"
      exit_code=0
    elif [[ "$MIRROR_LOG" == "1" ]]; then
      if (( ${#TIMEOUT_CMD[@]} > 0 )); then
        "${TIMEOUT_CMD[@]}" "${cmd[@]}" 2>&1 | tee -a "$ALL_LOG" | tee -a "$log_file"
      else
        "${cmd[@]}" 2>&1 | tee -a "$ALL_LOG" | tee -a "$log_file"
      fi
      exit_code=${PIPESTATUS[0]}
    else
      if (( ${#TIMEOUT_CMD[@]} > 0 )); then
        "${TIMEOUT_CMD[@]}" "${cmd[@]}" 2>&1 | tee -a "$log_file"
      else
        "${cmd[@]}" 2>&1 | tee -a "$log_file"
      fi
      exit_code=${PIPESTATUS[0]}
    fi

    end_ts="$(date +%s)"
    duration=$(( end_ts - start_ts ))
    end_h="$(date '+%Y-%m-%d %H:%M:%S')"

    if (( exit_code == 0 )); then
      status="OK"
      ok_rounds=$(( ok_rounds + 1 ))
    else
      status="FAILED"
      fail_rounds=$(( fail_rounds + 1 ))
      failed_list+=( "轮次${round}(并发${c}/rep${rep})" )
    fi

    # 解析 10 个指标
    metrics="$(read_round_metrics "$result_file")"
    IFS=$'\x1f' read -r ttft_mean ttft_p90 tpot_mean tpot_p90 ttot_p90_ms \
                       req_per_s input_tps output_tps completed total_json <<< "$metrics"

    # 成功率
    success_rate=""
    if [[ -n "$completed" && -n "$total_json" && "$total_json" != "0" ]]; then
      success_rate="$(awk -v a="$completed" -v b="$total_json" 'BEGIN{printf "%.3f", (a/b)*100}')"
    fi

    # TTOT P90 转秒
    ttot_p90_s=""
    if [[ -n "$ttot_p90_ms" ]]; then
      ttot_p90_s="$(awk -v v="$ttot_p90_ms" 'BEGIN{printf "%.3f", v/1000}')"
    fi

    # 是否满足锚定值(仅 P90 + 成功率; 30分钟/无OOM 需人工确认)
    meets="-"
    if [[ -n "$ttft_p90" && -n "$tpot_p90" && -n "$success_rate" ]]; then
      meets="YES"
      if (( TTFT_ANCHOR_MS > 0 )); then
        awk -v a="$ttft_p90" -v b="$TTFT_ANCHOR_MS" 'BEGIN{exit !(a>b)}' && meets="NO"
      fi
      if (( TPOT_ANCHOR_MS > 0 )); then
        awk -v a="$tpot_p90" -v b="$TPOT_ANCHOR_MS" 'BEGIN{exit !(a>b)}' && meets="NO"
      fi
      awk -v a="$success_rate" -v b="$SUCCESS_RATE_MIN" 'BEGIN{exit !(a<b)}' && meets="NO"
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$round" "$c" "$num_prompts" "$RANDOM_INPUT_LEN" "$RANDOM_OUTPUT_LEN" \
      "$exit_code" "$status" "$duration" \
      "$TTFT_ANCHOR_MS" "$ttft_mean" "$ttft_p90" \
      "$TPOT_ANCHOR_MS" "$tpot_mean" "$tpot_p90" \
      "$ttot_p90_s" "$req_per_s" "$input_tps" "$output_tps" \
      "$success_rate" "$meets" "$result_file" "$log_file" >> "$SUMMARY_TSV"

    {
      echo "--------------------------------------------------------------"
      echo " end_time    : $end_h"
      echo " duration    : ${duration}s"
      echo " exit_code   : $exit_code  ($status)"
      echo " ttft  mean/p90 : ${ttft_mean} / ${ttft_p90} ms  (锚定 ${TTFT_ANCHOR_MS}ms)"
      echo " tpot  mean/p90 : ${tpot_mean} / ${tpot_p90} ms  (锚定 ${TPOT_ANCHOR_MS}ms)"
      echo " ttot  p90      : ${ttot_p90_s} s"
      echo " throughput     : req/s=${req_per_s} in_tps=${input_tps} out_tps=${output_tps}"
      echo " success_rate   : ${success_rate}%  (completed=${completed}/${total_json})"
      echo " meets_anchor   : ${meets}"
      echo "--------------------------------------------------------------"
    } >> "$log_file"

    render_summary running

    echo "[轮次 $round/$TOTAL_ROUNDS] 结束: $status, 耗时 ${duration}s, 满足锚定=${meets}"
    echo "  TTFT mean/p90 = ${ttft_mean} / ${ttft_p90} ms"
    echo "  TPOT mean/p90 = ${tpot_mean} / ${tpot_p90} ms"
    echo "  TTOT p90 = ${ttot_p90_s} s, 成功率 = ${success_rate}%"
    echo "  汇总已更新: $SUMMARY_TSV / $SUMMARY_MD"
    if (( exit_code != 0 )); then
      echo "  提示: 该轮失败, 详细报错见上方输出与 $log_file"
    fi

    if (( round < TOTAL_ROUNDS )) && (( SLEEP_BETWEEN > 0 )) && [[ "$DRY_RUN" != "1" ]]; then
      echo "等待 ${SLEEP_BETWEEN}s 后进入下一轮 ..."
      sleep "$SLEEP_BETWEEN"
    fi
  done
done

# ------------------------------ 收尾汇总 ------------------------------
finish_h="$(date '+%Y-%m-%d %H:%M:%S')"
render_summary done

echo ""
echo "=================================================================="
echo " 全部轮次完成 (结束时间: $finish_h)"
echo " 成功: $ok_rounds  失败: $fail_rounds  总计: $TOTAL_ROUNDS"
if (( fail_rounds > 0 )); then
  echo " 失败轮次: ${failed_list[*]}"
fi
echo " 汇总表    : $SUMMARY_TSV"
echo " Markdown  : $SUMMARY_MD"
echo " 逐轮日志  : $LOG_DIR/"
echo " 结果 JSON : $RESULT_DIR/"
echo " 命令清单  : $CMD_FILE"
echo "=================================================================="

if command -v column >/dev/null 2>&1; then
  echo ""
  column -t -s "$(printf '\t')" "$SUMMARY_TSV"
fi

if (( fail_rounds == 0 )); then
  exit 0
else
  exit 1
fi
