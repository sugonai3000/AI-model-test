#!/usr/bin/env bash
# =============================================================================
# 推理服务 · 最大稳定并发档「30 分钟稳定运行」验证（vllm bench serve 版）
# 方案 §6.1.3 第 4 条：最大并发档连续运行不少于 30 分钟，无 OOM / 服务崩溃
#
# 做法: 按固定并发分块重复压测直到累计时长 >= MINUTES 分钟
#       每块 num_prompts = 并发 x CHUNK_MULT，逐块判定 TTFT/TPOT P90 锚定
#
# 用法:
#   bash xb_stability_vllm.sh 64K 128 30        # 档位 / 并发 / 分钟数
#   DRY_RUN=1 bash xb_stability_vllm.sh 64K 128 30
#   bash xb_stability_vllm.sh 256K 8 30
#
# 参数也可用环境变量: BASE_URL MODEL VLLM_BIN SEED TEMPERATURE TOP_P
#                    CHUNK_MULT MAX_CHUNKS STOP_ON_FAIL FLUSH_ENABLE ...
# =============================================================================

set -uo pipefail

############################### 配置区 ###############################

VLLM_BIN="${VLLM_BIN:-vllm}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
BASE_URL="${BASE_URL:-http://127.0.0.1:8000}"
ENDPOINT="${ENDPOINT:-/v1/completions}"
BACKEND="${BACKEND:-vllm}"
MODEL="${MODEL:-/path/to/model}"

# 档位表（与主脚本一致）
TIERS=(
  "1K:1024:512:Nopc:5000"
  "4K:4096:512:Nopc:5000"
  "16K:16384:1024:Nopc:10000"
  "32K:32768:1024:Nopc:15000"
  "64K:65536:1024:pc90:20000"
  "128K:131072:1024:pc90:30000"
  "256K:262144:1024:pc90:40000"
)
TPOT_ANCHOR_MS="${TPOT_ANCHOR_MS:-50}"
PREFIX_PCT="${PREFIX_PCT:-90}"

SEED="${SEED:-10801}"
TEMPERATURE="${TEMPERATURE:-0}"
TOP_P="${TOP_P:-1}"
METRIC_PERCENTILES="${METRIC_PERCENTILES:-50,90,99}"
PERCENTILE_METRICS="${PERCENTILE_METRICS:-ttft,tpot,itl,e2el}"

CHUNK_MULT="${CHUNK_MULT:-5}"       # 每块请求数 = 并发 x 5
MAX_CHUNKS="${MAX_CHUNKS:-0}"       # >0 时最多跑多少块（安全阀，0=不限）
STOP_ON_FAIL="${STOP_ON_FAIL:-1}"   # 连续 2 块不达标则停止
SLEEP_BETWEEN="${SLEEP_BETWEEN:-10}"
ROUND_TIMEOUT="${ROUND_TIMEOUT:-0}"
DRY_RUN="${DRY_RUN:-0}"
MIRROR_LOG="${MIRROR_LOG:-1}"
OUT_ROOT="${OUT_ROOT:-}"
RUN_NAME="${RUN_NAME:-stability_$(date +%Y%m%d_%H%M%S)}"

FLUSH_ENABLE="${FLUSH_ENABLE:-1}"
FLUSH_PATH="${FLUSH_PATH:-/flush_cache}"
FLUSH_URL="${FLUSH_URL:-}"
FLUSH_CMD="${FLUSH_CMD:-}"

export PYTHONUNBUFFERED="${PYTHONUNBUFFERED:-1}"
EXTRA_ARGS=()

############################### 入参 ###############################

TIER_NAME="${1:-}"; CONC="${2:-}"; MINUTES="${3:-30}"
if [[ -z "$TIER_NAME" || -z "$CONC" ]]; then
  echo "用法: bash $(basename "$0") <档位> <并发> [分钟数=30]" >&2
  echo "  例: bash $(basename "$0") 64K 128 30" >&2
  exit 2
fi
if ! [[ "$CONC" =~ ^[0-9]+$ ]] || ! [[ "$MINUTES" =~ ^[0-9]+$ ]]; then
  echo "错误: 并发与分钟数必须为非负整数" >&2; exit 2
fi
shift 3 2>/dev/null || shift $#
# 第 4 个参数起才是透传给 vllm bench serve 的额外参数
EXTRA_ARGS=("$@")

############################### 档位解析 ###############################

TIER_TOTAL=""; TIER_OUT=""; TIER_GROUP=""; TIER_ANCHOR=""
for entry in "${TIERS[@]}"; do
  IFS=: read -r n total out group anchor <<< "$entry"
  if [[ "$n" == "$TIER_NAME" ]]; then
    TIER_TOTAL="$total"; TIER_OUT="$out"; TIER_GROUP="$group"; TIER_ANCHOR="$anchor"
    break
  fi
done
if [[ -z "$TIER_TOTAL" ]]; then
  echo "错误: 未知档位 '$TIER_NAME'（可选: ${TIERS[*]%%:*}）" >&2; exit 2
fi
if [[ "$TIER_GROUP" == "pc90" ]]; then
  TIER_PREFIX=$(( TIER_TOTAL * PREFIX_PCT / 100 ))
  TIER_INPUT=$(( TIER_TOTAL - TIER_PREFIX ))
else
  TIER_PREFIX=0; TIER_INPUT="$TIER_TOTAL"
fi

############################### 目录与工具 ###############################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
OUT_ROOT="${OUT_ROOT:-$SCRIPT_DIR/bench_results}"
RUN_DIR="$OUT_ROOT/$RUN_NAME"
RESULT_DIR="$RUN_DIR/results"
LOG_DIR="$RUN_DIR/logs"
ALL_LOG="$RUN_DIR/all_chunks.log"
CHUNKS_TSV="$RUN_DIR/chunks.tsv"
SUMMARY_MD="$RUN_DIR/stability_summary.md"
mkdir -p "$RESULT_DIR" "$LOG_DIR"
: > "$ALL_LOG"
: > "$CHUNKS_TSV"
printf '%s\n' "chunk	conc	num_prompts	elapsed_s	exit	judge	ttft_p50_ms	ttft_p90_ms	tpot_p90_ms	e2el_p90_ms	output_tps	rps	success_rate	completed	failed	result_json" > "$CHUNKS_TSV"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

TIMEOUT_CMD=()
(( ROUND_TIMEOUT > 0 )) && command -v timeout >/dev/null 2>&1 && TIMEOUT_CMD=(timeout "$ROUND_TIMEOUT")

PY_EXTRACT='
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)

def g(*keys):
    for k in keys:
        v = d.get(k)
        if v is not None:
            return v
    return ""

order = [("p90_ttft_ms",), ("p90_tpot_ms",), ("p90_itl_ms",), ("p90_e2el_ms",),
         ("median_ttft_ms", "p50_ttft_ms"), ("median_tpot_ms", "p50_tpot_ms"),
         ("mean_e2el_ms",), ("output_throughput",), ("request_throughput",),
         ("completed",), ("failed",), ("Benchmark duration (s)",)]
vals = []
for keys in order:
    v = g(*keys)
    vals.append("" if v == "" else str(v))
print("\t".join(vals))
'
EMPTY_M=$'\t\t\t\t\t\t\t\t\t\t\t'

read_metrics() {
  local f="$1" out n
  [[ -s "$f" ]] || { printf '%s\n' "$EMPTY_M"; return; }
  out="$("$PYTHON_BIN" -c "$PY_EXTRACT" "$f" 2>/dev/null)"
  n="$(printf '%s' "$out" | awk -F'\t' '{print NF}')"
  if [[ "$n" == "12" ]]; then printf '%s\n' "$out"; else printf '%s\n' "$EMPTY_M"; fi
}

judge_pass() {
  awk -v a="$1" -v b="$2" -v c="$3" -v d="$4" 'BEGIN{ if (a=="" || b=="") exit 1; exit !(a<=c && b<=d) }'
}

agg() {
  awk -F'\t' -v c="$2" 'NF>=c && $c ~ /^-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?$/ {
          v=$c+0; s+=v; n++; if(n==1||v>mx)mx=v; if(n==1||v<mn)mn=v}
       END{ if(n>0) printf "%.2f\t%.2f\t%.2f", s/n, mx, mn; else printf "\t\t" }' "$1"
}

flush_cache() {
  [[ "$FLUSH_ENABLE" == "1" ]] || return 0
  if [[ -n "$FLUSH_CMD" ]]; then
    log "前缀缓存清理: $FLUSH_CMD"; bash -c "$FLUSH_CMD" >> "$ALL_LOG" 2>&1 || true; return 0
  fi
  command -v curl >/dev/null 2>&1 || { log "警告: 无 curl，跳过清理"; return 0; }
  local url="${FLUSH_URL:-${BASE_URL%/}${FLUSH_PATH}}" code
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$url" --max-time 30 2>/dev/null || echo 000)"
  log "前缀缓存清理: POST $url -> HTTP $code"
  return 0
}

render_summary() {
  local phase="$1" tmp="$RUN_DIR/.stability_summary.md.tmp"
  {
    echo "# 档位 $TIER_NAME 最大稳定并发（$CONC）30 分钟稳定验证"
    echo ""
    echo "- 目标时长: ${MINUTES} 分钟；块大小: num_prompts = 并发 x $CHUNK_MULT"
    echo "- 输入: 总长 $TIER_TOTAL（prefix $TIER_PREFIX + 后缀 $TIER_INPUT），输出 $TIER_OUT"
    echo "- 锚定: TTFT P90 <= $TIER_ANCHOR ms，TPOT P90 <= ${TPOT_ANCHOR_MS} ms"
    echo "- 更新时间: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "- 状态: ${phase}"
    echo ""
    echo "## 逐块结果"
    echo ""
    echo "| 块 | 并发 | 请求数 | 耗时(s) | 累计(min) | 判定 | TTFT P90 | TPOT P90 | E2EL P90 | 输出吞吐 | RPS | 成功率(%) |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
    local f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16
    local cum=0
    while IFS=$'\t' read -r f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16; do
      [[ -z "$f1" ]] && continue
      cum="$(awk -v c="$cum" -v e="$f4" 'BEGIN{printf "%.2f", (c+e)/60}')"
      printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' \
        "$f1" "$f2" "$f3" "$f4" "$cum" "$f6" "$f8" "$f9" "$f10" "$f11" "$f12" "$f13"
    done < <(tail -n +2 "$CHUNKS_TSV")
    if [[ -s "$CHUNKS_TSV" ]] && [[ "$(wc -l < "$CHUNKS_TSV")" -gt 1 ]]; then
      echo ""
      echo "## 全程汇总"
      echo ""
      echo "| 指标 | mean | max | min |"
      echo "| --- | --- | --- | --- |"
      local a2 a3 a4
      read -r a2 a3 a4 <<< "$(agg "$CHUNKS_TSV" 8)";   printf '| TTFT P90 (ms) | %s | %s | %s |\n' "$a2" "$a3" "$a4"
      read -r a2 a3 a4 <<< "$(agg "$CHUNKS_TSV" 9)";   printf '| TPOT P90 (ms) | %s | %s | %s |\n' "$a2" "$a3" "$a4"
      read -r a2 a3 a4 <<< "$(agg "$CHUNKS_TSV" 10)";  printf '| E2EL P90 (ms) | %s | %s | %s |\n' "$a2" "$a3" "$a4"
      read -r a2 a3 a4 <<< "$(agg "$CHUNKS_TSV" 11)";  printf '| 输出吞吐 (tok/s) | %s | %s | %s |\n' "$a2" "$a3" "$a4"
      read -r a2 a3 a4 <<< "$(agg "$CHUNKS_TSV" 12)";  printf '| RPS | %s | %s | %s |\n' "$a2" "$a3" "$a4"
      read -r a2 a3 a4 <<< "$(agg "$CHUNKS_TSV" 13)";  printf '| 成功率 (%%) | %s | %s | %s |\n' "$a2" "$a3" "$a4"
      echo ""
      echo "> 判定要求: 全程各块 TTFT/TPOT P90 均达标 + 无 OOM/服务崩溃 + 累计 >= ${MINUTES} 分钟。"
    fi
  } > "$tmp" && mv -f "$tmp" "$SUMMARY_MD"
}

############################### 执行 ###############################

echo "=================================================================="
echo " 30 分钟稳定验证: 档位=$TIER_NAME 并发=$CONC 目标=${MINUTES}min"
echo " 输入总长=$TIER_TOTAL（prefix=$TIER_PREFIX + 后缀=$TIER_INPUT）输出=$TIER_OUT"
echo " 锚定: TTFT P90 <= ${TIER_ANCHOR}ms  TPOT P90 <= ${TPOT_ANCHOR_MS}ms"
echo " 块大小: 并发 x $CHUNK_MULT    结果目录: $RUN_DIR"
echo "=================================================================="

if [[ "$TIER_GROUP" == "pc90" && "$DRY_RUN" != 1 && "${RESET_ENABLE:-0}" == 1 ]]; then flush_cache; fi

chunk=0
start_all="$(date +%s)"
fail_streak=0
all_pass=1

while true; do
  elapsed_all=$(( $(date +%s) - start_all ))
  (( elapsed_all >= MINUTES * 60 )) && break
  if (( MAX_CHUNKS > 0 && chunk >= MAX_CHUNKS )); then
    log "达到 MAX_CHUNKS=$MAX_CHUNKS，停止"; break
  fi
  (( fail_streak >= 2 && STOP_ON_FAIL == 1 )) && { log "连续 2 块不达标，停止"; break; }

  chunk=$(( chunk + 1 ))
  n=$(( CONC * CHUNK_MULT ))
  ts="$(date +%Y%m%d_%H%M%S)"
  tag="${TIER_NAME}_stab_c${CONC}_chunk${chunk}_n${n}"
  log_file="$LOG_DIR/${tag}_${ts}.log"
  result_file="$RESULT_DIR/vllm_bench_${tag}_${ts}.json"

  cmd=( "$VLLM_BIN" bench serve
    --backend "$BACKEND" --endpoint "$ENDPOINT" --base-url "$BASE_URL"
    --model "$MODEL"
    --dataset-name random
    --random-input-len "$TIER_INPUT"
    --random-prefix-len "$TIER_PREFIX"
    --random-output-len "$TIER_OUT"
    --max-concurrency "$CONC"
    --num-prompts "$n"
    --seed "$SEED"
    --temperature "$TEMPERATURE"
    --metric-percentiles "$METRIC_PERCENTILES"
    --percentile-metrics "$PERCENTILE_METRICS"
    --save-result --result-dir "$RESULT_DIR" --result-filename "$(basename "$result_file")"
    --ignore-eos )
  (( ${#EXTRA_ARGS[@]} > 0 )) && cmd+=( "${EXTRA_ARGS[@]}" )
  [[ -n "${TOP_P:-}" ]] && cmd+=( --top-p "$TOP_P" )

  {
    echo "=== chunk $chunk | 并发 $CONC | 请求数 $n | $(date '+%Y-%m-%d %H:%M:%S') ==="
    echo "command: ${cmd[*]}"
  } >> "$log_file"

  log "第 $chunk 块开始（已累计 $(( elapsed_all / 60 )) 分 $(( elapsed_all % 60 )) 秒）"
  t0="$(date +%s)"; exit_code=0
  if [[ "$DRY_RUN" == "1" ]]; then
    echo "[dry-run] ${cmd[*]}"
  else
    if (( ${#TIMEOUT_CMD[@]} > 0 )); then
      if [[ "$MIRROR_LOG" == "1" ]]; then "${TIMEOUT_CMD[@]}" "${cmd[@]}" 2>&1 | tee -a "$ALL_LOG" | tee -a "$log_file"; else "${TIMEOUT_CMD[@]}" "${cmd[@]}" 2>&1 | tee -a "$log_file"; fi
    else
      if [[ "$MIRROR_LOG" == "1" ]]; then "${cmd[@]}" 2>&1 | tee -a "$ALL_LOG" | tee -a "$log_file"; else "${cmd[@]}" 2>&1 | tee -a "$log_file"; fi
    fi
    exit_code=${PIPESTATUS[0]}
  fi
  elapsed=$(( $(date +%s) - t0 ))

  m="$(read_metrics "$result_file")"
  IFS=$'\t' read -r M_TTFT90 M_TPOT90 M_ITL90 M_E2EL90 M_TTFT50 M_TPOT50 \
                  M_E2EL_MEAN M_OUTTPS M_RPS M_COMPLETED M_FAILED M_BENCH_DUR <<< "$m"
  M_SUCC=""
  if [[ -n "$M_COMPLETED" && -n "$M_FAILED" ]]; then
    M_SUCC="$(awk -v c="$M_COMPLETED" -v f="$M_FAILED" 'BEGIN{ t=c+f; if(t>0) printf "%.3f", 100*c/t }')"
  fi

  if [[ "$DRY_RUN" == "1" ]]; then judge="(dry-run)"; pass=1
  elif judge_pass "$M_TTFT90" "$M_TPOT90" "$TIER_ANCHOR" "$TPOT_ANCHOR_MS"; then judge="达标"; pass=1
  elif [[ -z "$M_TTFT90" || -z "$M_TPOT90" ]]; then judge="无结果/失败"; pass=0
  else judge="不达标"; pass=0; fi

  if (( pass == 1 )); then fail_streak=0; else fail_streak=$(( fail_streak + 1 )); all_pass=0; fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$chunk" "$CONC" "$n" "$elapsed" "$exit_code" "$judge" \
    "$M_TTFT50" "$M_TTFT90" "$M_TPOT90" "$M_E2EL90" "$M_OUTTPS" "$M_RPS" "$M_SUCC" \
    "$M_COMPLETED" "$M_FAILED" "$(basename "$result_file")" >> "$CHUNKS_TSV"

  log "第 $chunk 块结束: $judge（TTFT P90=${M_TTFT90:-/}ms TPOT P90=${M_TPOT90:-/}ms 成功率=${M_SUCC:-/}%）"
  render_summary "进行中（已跑 $chunk 块 / $(( $(date +%s) - start_all )) 秒）"
  (( SLEEP_BETWEEN > 0 )) && [[ "$DRY_RUN" != "1" ]] && sleep "$SLEEP_BETWEEN"
done

total_elapsed=$(( $(date +%s) - start_all ))
if (( all_pass == 1 && total_elapsed >= MINUTES * 60 )); then
  verdict="通过（全程达标且累计 ${total_elapsed}s >= ${MINUTES}min）"
elif (( total_elapsed < MINUTES * 60 )); then
  verdict="未跑满（累计 ${total_elapsed}s < $((MINUTES * 60))s，检查 MAX_CHUNKS / 失败停止条件）"
else
  verdict="不通过（存在不达标块，见 chunks.tsv）"
fi
render_summary "$verdict"

echo ""
echo "=================================================================="
echo " 稳定验证结束: $verdict"
echo " 逐块 TSV : $CHUNKS_TSV"
echo " 汇总     : $SUMMARY_MD"
echo " 日志     : $LOG_DIR/ ($ALL_LOG)"
echo " 备注     : OOM / 服务崩溃需人工核对服务端日志"
echo "=================================================================="
if command -v column >/dev/null 2>&1; then column -t -s "$(printf '\t')" "$CHUNKS_TSV"; fi
