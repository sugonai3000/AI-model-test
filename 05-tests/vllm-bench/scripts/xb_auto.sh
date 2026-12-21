#!/usr/bin/env bash
# =============================================================================
# 推理服务 · 挂机驱动（自动化）：把人换成脚本，逐点调用 xb_run.sh
#
# 定位：**不重复实现任何压测逻辑**——所有单点动作（清缓存门禁 / 参数注入 / 判定 / 记账）
#       都在 xb_run.sh 里；本脚本只负责"该跑哪个点、下一步跑什么"。
#       所以手动跑和挂机跑走的是同一条代码路径，结果可比、可互换。
#
# 每档流程（与手动一致）：
#   预热 → 升序探测（首挂即停，上限 PROBE_MAX）→ 若起点就挂则降序兜底 →
#   细化（×1.5 / 中点，最多 AUTO_REFINE_ROUNDS 轮）→ 正式 3 轮 → 30 分钟稳态
#
# 用法:
#   bash xb_auto.sh                 # 按 TIERS 顺序跑全部 7 档
#   bash xb_auto.sh 1K,4K           # 只跑指定档
#   bash xb_auto.sh --plan          # 只打印计划与预估，不压测
#
# 挂机（推荐）:
#   nohup bash xb_auto.sh > xb_auto.log 2>&1 &
#   tail -f xb_results/auto_progress.log     # 另开窗口看进度
#
# 可覆盖环境变量（都透传给 xb_run.sh）:
#   BASE_URL MODEL PYTHON_BIN BENCH_SH OUT_ROOT SEED RESET_* PROBE_MAX ...
#   AUTO_TIERS AUTO_STEADY AUTO_SKIP_WARMUP AUTO_REFINE_ROUNDS AUTO_MAX_HOURS
#   PROBE_MAX PROBE_START PROBE_MULTS FALLBACK_CONCS WARMUP_MIN STEADY_MIN
# =============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
XB="${XB_SH:-$SCRIPT_DIR/xb_run.sh}"
export OUT_ROOT="${OUT_ROOT:-$SCRIPT_DIR/xb_results}"
POINTS="$OUT_ROOT/points.tsv"
PROGRESS="$OUT_ROOT/auto_progress.log"
SUMMARY_TSV="$OUT_ROOT/auto_summary.tsv"
SUMMARY_MD="$OUT_ROOT/auto_summary.md"

TIERS_ORDER="${TIERS_ORDER:-1K 4K 16K 32K 64K 128K 256K}"
PROBE_MAX="${PROBE_MAX:-512}"          # 探测并发上限（1K 档建议直接给 1024）
PROBE_MULT="${PROBE_MULT:-3}"
FALLBACK_CONCS="${FALLBACK_CONCS:-4 2 1}"
AUTO_REFINE_ROUNDS="${AUTO_REFINE_ROUNDS:-2}"
AUTO_STEADY="${AUTO_STEADY:-1}"
AUTO_SKIP_WARMUP="${AUTO_SKIP_WARMUP:-0}"
AUTO_MAX_HOURS="${AUTO_MAX_HOURS:-12}"
WARMUP_MIN="${WARMUP_MIN:-5}"
STEADY_MIN="${STEADY_MIN:-30}"
MULTS="${PROBE_MULTS:-3 5}"            # 探测倍数；挂了之后用第 2 个倍数再探一次（防"样本太少误判"）
PLAN_ONLY=0

AUTO_TIERS="${AUTO_TIERS:-}"
if [[ "${1:-}" == "--plan" ]]; then PLAN_ONLY=1; shift; fi
[[ -n "${1:-}" && "${1:0:1}" != "-" ]] && AUTO_TIERS="$1"

mkdir -p "$OUT_ROOT" 2>/dev/null || true

log() { printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*"; }
prog() { printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" | tee -a "$PROGRESS" >/dev/null; }

# 档位 → 探测起点（依据历史：券商 A 档 2K/256 实测 c400~c500，故短档起点抬高，省时间）
probe_start() {
  [[ -n "${PROBE_START:-}" ]] && { echo "$PROBE_START"; return; }
  case "$1" in
    1K)   echo 64  ;;
    4K)   echo 32  ;;
    16K)  echo 16  ;;
    32K)  echo 16  ;;
    64K)  echo 8   ;;
    128K) echo 8   ;;
    256K) echo 4   ;;
    *)    echo 8   ;;
  esac
}

# 单点调用：$1=tier $2=conc $3=阶段选项(可空)
# 返回: 0=达标  1=不达标/其他  2=清缓存门禁中止（必须全局停）
run_point() {
  local tier="$1" conc="$2" opt="${3:-}"
  local before after rc new meets
  before="$( [[ -s "$POINTS" ]] && wc -l < "$POINTS" || echo 0 )"

  if (( PLAN_ONLY == 1 )); then
    echo "  [plan] bash $(basename "$XB") $tier $conc $opt"
    return 0
  fi

  bash "$XB" "$tier" "$conc" $opt
  rc=$?

  after="$( [[ -s "$POINTS" ]] && wc -l < "$POINTS" || echo 0 )"
  new=$(( after - before ))
  if (( new == 0 )); then
    prog "  ⛔ $tier/$conc$opt 未产生任何记录（exit=$rc，多半是清缓存门禁未通过）"
    return 2
  fi
  meets="$(tail -1 "$POINTS" | cut -f21)"
  prog "  · $tier/$conc$opt → $meets"
  [[ "$meets" == "达标" ]] && return 0
  return 1
}

# 判断是否超时预算
budget_ok() {
  local used=$(( $(date +%s) - START_TS ))
  (( used < AUTO_MAX_HOURS * 3600 ))
}

# ======================= 计划展示 =======================
TIER_LIST=""
for t in $TIERS_ORDER; do
  [[ -n "$AUTO_TIERS" && ",$AUTO_TIERS," != *",$t,"* ]] && continue
  [[ -n "${SKIP_TIERS:-}" && ",$SKIP_TIERS," == *",$t,"* ]] && continue
  TIER_LIST="$TIER_LIST $t"
done

echo "=================================================================="
echo " 推理服务 · 挂机驱动"
echo " 档位      :$TIER_LIST"
echo " 探测上限  : PROBE_MAX=$PROBE_MAX（1K 档大概率超 256，可 PROBE_MAX=1024）"
echo " 时长预算  : AUTO_MAX_HOURS=${AUTO_MAX_HOURS}h    稳态: $([[ "$AUTO_STEADY" == 1 ]] && echo "跑（${STEADY_MIN}min/档）" || echo 跳过)"
echo " 预热      : $([[ "$AUTO_SKIP_WARMUP" == 1 ]] && echo 跳过 || echo "跑（${WARMUP_MIN}min/档）")"
echo " 子脚本    : $XB"
echo " 结果目录  : $OUT_ROOT"
echo "=================================================================="

if [[ ! -f "$XB" ]]; then echo "错误: 找不到 $XB" >&2; exit 2; fi
if (( PLAN_ONLY == 0 )); then
  [[ -s "$POINTS" ]] || printf '%s\n' "ts	tier	conc	phase	rep	num_prompts	prefix_len	suffix_len	output_len	exit	ttft_p90	tpot_p90	e2el_p90	out_tps	rps	in_tps	succ_pct	completed	failed	duration_s	meets" > "$POINTS"
  [[ -s "$SUMMARY_TSV" ]] || printf '%s\n' "tier	max_stable	probe_ok	first_fail	refine	formal_ttft90_mean	tpot90_mean	out_tps_mean	stable_verdict	note" > "$SUMMARY_TSV"
  prog "=== 挂机开始（档位:$TIER_LIST）==="
fi

START_TS="$(date +%s)"
STOP_ALL=0
REMAIN_TIERS=""

# ======================= 主循环 =======================
for TIER in $TIER_LIST; do
  (( STOP_ALL == 1 )) && { REMAIN_TIERS="$REMAIN_TIERS $TIER"; continue; }
  if (( PLAN_ONLY == 0 )) && ! budget_ok; then
    prog "⏰ 已用满 ${AUTO_MAX_HOURS}h 预算，收工；剩余档位:$TIER 起（次日直接重跑本脚本即可续，points.tsv 不会丢）"
    STOP_ALL=1; REMAIN_TIERS="$REMAIN_TIERS $TIER"; continue
  fi

  START_CONC="$(probe_start "$TIER")"
  (( START_CONC > PROBE_MAX )) && START_CONC="$PROBE_MAX"

  echo ""
  echo "##################################################################"
  echo "# [$TIER] 探测起点 c$START_CONC → 上限 c$PROBE_MAX"
  echo "##################################################################"
  prog "=== [$TIER] 开始（起点 c$START_CONC，上限 c$PROBE_MAX）==="

  # ---------- 预热 ----------
  if [[ "$AUTO_SKIP_WARMUP" != "1" ]]; then
    prog "[$TIER] 预热（${WARMUP_MIN}min）"
    run_point "$TIER" "$START_CONC" "--warmup" >/dev/null || true
  fi

  # 本档起始行号：后面所有聚合只看本次新增行（points.tsv 是跨 run 累积的）
  tier_start_line="$( [[ -s "$POINTS" ]] && wc -l < "$POINTS" || echo 0 )"

  # ---------- 探测 ----------
  last_ok=0; first_fail=0; top_reached=0
  c="$START_CONC"
  while (( c <= PROBE_MAX )); do
    if ! budget_ok && (( PLAN_ONLY == 0 )); then STOP_ALL=1; break; fi
    if run_point "$TIER" "$c" ""; then
      last_ok="$c"
    else
      rc=$?
      if (( rc == 2 )); then STOP_ALL=1; break; fi
      # 首挂点：用更大样本（第 2 个倍数）复核一次，防"样本太少误判"
      second="${MULTS##* }"
      if [[ "$second" != "$PROBE_MULT" ]]; then
        prog "[$TIER] c$c 首挂 → 用 NUM_PROMPTS=$second 倍复核一次"
        if run_point "$TIER" "$c" "--probe --repeat 1 --prompts $(( c * second ))"; then
          last_ok="$c"
        else
          first_fail="$c"; break
        fi
      else
        first_fail="$c"; break
      fi
    fi
    next=$(( c * 2 ))
    (( next > PROBE_MAX )) && { top_reached=1; break; }
    c="$next"
  done
  (( STOP_ALL == 1 )) && { REMAIN_TIERS="$REMAIN_TIERS $TIER"; continue; }

  NOTE=""
  if (( first_fail == 0 )); then
    top_reached=1
    NOTE="未触顶（探测上限 c$PROBE_MAX 仍达标，建议 PROBE_MAX 加倍重探）"
  fi

  # 起点就挂 → 降序兜底
  if (( last_ok == 0 && first_fail > 0 )); then
    prog "[$TIER] 起点 c$first_fail 即不达标 → 降序兜底: $FALLBACK_CONCS"
    for c in $FALLBACK_CONCS; do
      (( c >= first_fail )) && continue
      if run_point "$TIER" "$c" ""; then last_ok="$c"; NOTE="降级（起点不达标，兜底到 c$c）"; break; fi
    done
  fi

  if (( last_ok == 0 )); then
    prog "[$TIER] ❌ 该档无达标并发，记 /"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$TIER" "/" "0" "${first_fail:-0}" "-" "-" "-" "-" "-" "$NOTE（最低点仍不达标）" >> "$SUMMARY_TSV"
    continue
  fi

  # ---------- 细化（×1.5 / 中点，最多 N 轮）----------
  refine_used=0
  r=0
  while (( r < AUTO_REFINE_ROUNDS )) && (( first_fail > 0 )) && (( first_fail - last_ok > 4 )); do
    if ! budget_ok && (( PLAN_ONLY == 0 )); then STOP_ALL=1; break; fi
    mid=$(( last_ok * 3 / 2 ))
    if (( mid <= last_ok || mid >= first_fail )); then mid=$(( (last_ok + first_fail) / 2 )); fi
    if (( mid <= last_ok || mid >= first_fail )); then break; fi
    r=$(( r + 1 ))
    prog "[$TIER] 细化第 $r 轮：c$mid（区间 [$last_ok, $first_fail]）"
    if run_point "$TIER" "$mid" "--refine"; then last_ok="$mid"; refine_used="$mid"; else first_fail="$mid"; fi
  done
  (( STOP_ALL == 1 )) && { REMAIN_TIERS="$REMAIN_TIERS $TIER"; continue; }

  # ---------- 正式 3 轮 ----------
  if (( PLAN_ONLY == 1 )); then
    echo "  [plan] bash $(basename "$XB") $TIER $last_ok --formal   (×3 轮)"
  else
    prog "[$TIER] 正式：c$last_ok × 3 轮"
    for rep in 1 2 3; do
      if ! budget_ok; then STOP_ALL=1; break; fi
      run_point "$TIER" "$last_ok" "--formal" >/dev/null || true
    done
    (( STOP_ALL == 1 )) && { REMAIN_TIERS="$REMAIN_TIERS $TIER"; continue; }
    # 只聚合【本档本次】的 formal 行（NR>tier_start_line）
    f_ttft="$(awk -F'\t' -v t="$TIER" -v s="$tier_start_line" 'NR>s && $2==t && $4=="formal" && $11+0>0 {sum+=$11;n++} END{if(n)printf "%.0f", sum/n}' "$POINTS")"
    f_tpot="$(awk -F'\t' -v t="$TIER" -v s="$tier_start_line" 'NR>s && $2==t && $4=="formal" && $12+0>0 {sum+=$12;n++} END{if(n)printf "%.1f", sum/n}' "$POINTS")"
    f_otps="$(awk -F'\t' -v t="$TIER" -v s="$tier_start_line" 'NR>s && $2==t && $4=="formal" && $14+0>0 {sum+=$14;n++} END{if(n)printf "%.0f", sum/n}' "$POINTS")"
  fi

  # ---------- 稳态 ----------
  verdict="-"
  if [[ "$AUTO_STEADY" == "1" ]]; then
    if budget_ok || (( PLAN_ONLY == 1 )); then
      prog "[$TIER] 稳态：c$last_ok 连续 ${STEADY_MIN} 分钟"
      out="$OUT_ROOT/auto_${TIER}_steady.log"
      if (( PLAN_ONLY == 1 )); then echo "  [plan] bash $(basename "$XB") $TIER $last_ok --steady"
      else
        bash "$XB" "$TIER" "$last_ok" --steady > "$out" 2>&1
        verdict="$(grep -m1 '\[稳态结论\]' "$out" | sed 's/.*\[稳态结论\] //' || echo '未取到结论')"
        prog "[$TIER] 稳态结论: $verdict"
      fi
    else
      prog "[$TIER] 预算用尽，跳过稳态"; verdict="跳过（预算用尽）"
    fi
  fi

  topflag="-"; (( top_reached == 1 )) && topflag="未触顶"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$TIER" "$last_ok" "$topflag" "${first_fail:-0}" "${refine_used:--}" \
    "${f_ttft:--}" "${f_tpot:--}" "${f_otps:--}" "$verdict" "${NOTE:--}" >> "$SUMMARY_TSV"
  prog "=== [$TIER] 完成：最大稳定并发 = c$last_ok ${NOTE:+（$NOTE）} ==="
done

# ======================= 收尾 =======================
# 生成 md 汇总
if (( PLAN_ONLY == 0 )); then
  {
    echo "# 挂机汇总（推理服务 · 最大稳定并发）"
    echo ""
    echo "- 生成时间: $(date '+%Y-%m-%d %H:%M:%S')    子脚本: \`$XB\`"
    echo "- 探测上限: c$PROBE_MAX    档位:$TIER_LIST"
    echo ""
    echo "| 档位 | 最大稳定并发 | 是否触顶 | 首挂点 | 细化点 | 正式 TTFT P90 均值(ms) | TPOT P90 均值(ms) | 输出吞吐均值(tok/s) | 稳态结论 | 备注 |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
    tail -n +2 "$SUMMARY_TSV" | awk -F'\t' '{printf "| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n", $1,$2,$3,$4,$5,$6,$7,$8,$9,$10}'
    echo ""
    echo "> 逐点明细见 \`points.tsv\`；本表只汇总每档结论。全部达标项仍需人工确认成功率/OOM（方案 §6.1.3）。"
  } > "$SUMMARY_MD"
fi

echo ""
echo "=================================================================="
echo " 挂机结束（用时 $(( ($(date +%s) - START_TS) / 60 )) 分钟）"
[[ -n "$REMAIN_TIERS" ]] && echo " ⏸ 未完成档位:$REMAIN_TIERS（次日重跑本脚本可续）"
echo " 档级汇总 : $SUMMARY_MD"
echo " 逐点明细 : $POINTS"
echo " 进度流水 : $PROGRESS"
echo " 出完整报表: bash $(basename "$XB") --report"
echo "=================================================================="
if (( STOP_ALL == 1 )); then
  echo " ⛔ 因清缓存门禁失败或预算用尽而停止（不是崩溃）。先排查清缓存端点再续跑。" >&2
  exit 1
fi
exit 0
