#!/usr/bin/env bash
# =============================================================================
# 推理服务 · 压测编排层（半自动：每个点一条命令）
#
# 设计前提：**不修改 run_vllm_bench.sh**。本脚本只在外面兜四件事：
#   ① 档位表 → 自动算 输入/共享前缀/输出/锚定值（避免手填出错）
#   ② 清前缀缓存【硬门禁】：每次调用前 reset，HTTP 非 200/204 即停，绝不带残留跑
#   ③ REPEAT 外部循环（给 run_vllm_bench.sh 传 REPEAT=1）→ 每轮之间才插得进 reset
#   ④ 判定 + 记账：从该次 run 的 results/*.json 自算（不依赖脚本的 meets 列）
#      追加到 points.tsv，并给出"下一步该跑哪个点"的建议
#
# 用法:
#   bash xb_run.sh <档位> <并发> [阶段选项]
#
#   档位: 1K 4K 16K 32K 64K 128K 256K
#   阶段: --probe(默认) --refine --formal --warmup --steady
#
#   bash xb_run.sh 64K 8                     # 探测点（num_prompts = 并发×3）
#   bash xb_run.sh 64K 16                    # 下一个探测点
#   bash xb_run.sh 64K 12 --refine           # 首挂点后插的细化点
#   bash xb_run.sh 64K 8 --formal            # 正式 3 轮（num_prompts = 并发×5）
#   bash xb_run.sh 64K 8 --steady            # 30 分钟稳态（自动按实测 RPS 放大请求数）
#   bash xb_run.sh 64K 8 --warmup            # 预热（WARMUP_MIN 分钟）
#   bash xb_run.sh --report                  # 不跑，汇总已有数据出表
#   bash xb_run.sh 64K 8 --dry-run           # 只打印将执行的命令（不写 points.tsv）
#
# 清缓存端点（2026-10 核对）:
#   vLLM   : POST /reset_prefix_cache   ← 新版本需服务端开 VLLM_SERVER_DEV_MODE=1；
#                                         PD 分离挂 connector 时加 ?reset_external=true
#   SGLang : POST /flush_cache          ← 服务不空闲会返 400，加 ?timeout=30 会轮询等空闲
#   其他平台: 用 RESET_CMD="你的清理命令"
#   不指定 RESET_URL 时，本脚本按上面两个候选端点自动探测（并打印哪个生效）。
#
# 可覆盖环境变量:
#   BENCH_SH BASE_URL MODEL PYTHON_BIN SEED TEMPERATURE
#   OUT_ROOT RESET_ENABLE RESET_URL RESET_CMD RESET_TIMEOUT RESET_QUERY
#   REPEAT PROMPTS TARGET_MIN STEADY_MIN STEADY_AUTOSIZE STEADY_MAX_CHUNKS WARMUP_MIN
#   TPOT_ANCHOR_MS SUCCESS_RATE_MIN PROBE_MAX SLEEP_BETWEEN
# =============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

# ======================= 环境（现场主要改这里）=======================
BENCH_SH="${BENCH_SH:-$SCRIPT_DIR/run_vllm_bench.sh}"
BASE_URL="${BASE_URL:-http://127.0.0.1:8000}"
MODEL="${MODEL:-/path/to/model}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
SEED="${SEED:-10801}"
TEMPERATURE="${TEMPERATURE:-0}"
OUT_ROOT="${OUT_ROOT:-$SCRIPT_DIR/xb_results}"

# ---- 服务接口对齐（按现场服务的实际暴露方式设置）----
# 默认按"Chat 端点"配置（对齐实测的 GLM5.2 服务：POST /v1/chat/completions）：
#   ENDPOINT=/v1/chat/completions + BACKEND=openai-chat
# 若服务只提供补全接口：export ENDPOINT=/v1/completions BACKEND=vllm
ENDPOINT="${ENDPOINT:-/v1/chat/completions}"
BACKEND="${BACKEND:-openai-chat}"
# API 里传的模型名（与 curl 里的 "model" 一致）。留空则跟随下层脚本的 --model
SERVED_MODEL_NAME="${SERVED_MODEL_NAME:-}"
# 透传给下层脚本的额外参数（会被它原样转发给 vllm bench serve）。例：
#   BENCH_ARGS='--extra-body {"chat_template_kwargs":{"enable_thinking":false}}'
BENCH_ARGS="${BENCH_ARGS:-}"

# 清缓存（硬门禁）
RESET_ENABLE="${RESET_ENABLE:-0}"          # 0 = 关闭（仅调试用）
RESET_URL="${RESET_URL:-}"                 # 留空 = 自动探测候选端点
RESET_CMD="${RESET_CMD:-}"                 # 自备清理命令（优先于端点探测）
RESET_TIMEOUT="${RESET_TIMEOUT:-30}"
RESET_QUERY="${RESET_QUERY:-}"             # 追加查询串，如 reset_external=true 或 timeout=30
RESET_RETRY="${RESET_RETRY:-3}"            # 每个端点最多尝试次数（服务繁忙/抖动时有用）
RESET_RETRY_SLEEP="${RESET_RETRY_SLEEP:-3}"  # 重试间隔秒数
RESET_IGNORE_ERROR="${RESET_IGNORE_ERROR:-0}"  # 1=清理失败也继续（仅调试！数据不可交付）
# —— PD 分离场景：router 会聚合各 worker 的 flush 结果（部分失败时返回 206 + partial_success）——
# 哪些类型的 worker 清不掉可以容忍：默认 decode（D 侧 radix 缓存不参与本次 TTFT 口径，已与现场确认）
RESET_IGNORE_TYPES="${RESET_IGNORE_TYPES:-decode}"
RESET_IGNORE_WORKERS="${RESET_IGNORE_WORKERS:-}"   # 额外白名单，URL 子串，逗号/空格分隔
RESET_REQUIRE_ALL="${RESET_REQUIRE_ALL:-0}"        # 1 = 任何 worker 失败都算失败（最严格）

# ======================= 档位表（方案 §6.1）=======================
# 名称:总输入:输出:组(Nopc|pc90):TTFT锚定(ms)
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
SUCCESS_RATE_MIN="${SUCCESS_RATE_MIN:-99.5}"
PREFIX_PCT="${PREFIX_PCT:-90}"

# ======================= 默认倍数与轮数 =======================
PROBE_MULT=3      # 探测/细化: num_prompts = 并发 × 3
FORMAL_MULT=5     # 正式:      num_prompts = 并发 × 5
FORMAL_ROUNDS=3   # 正式轮数
WARMUP_MULT="${WARMUP_MULT:-10}"  # 无历史时的标定块：num_prompts = 并发 × 10
WARMUP_MIN="${WARMUP_MIN:-5}"
WARMUP_AUTOSIZE="${WARMUP_AUTOSIZE:-1}"       # 1: 按实测 RPS 放大，尽量单块跑满预热时长
WARMUP_MAX_CHUNKS="${WARMUP_MAX_CHUNKS:-0}"   # >0 时预热最多跑多少块（安全阀）
BENCH_TIMEOUT="${BENCH_TIMEOUT:-0}"           # >0 时给单次压测加外层超时（秒），防子脚本卡死
STEADY_MIN="${STEADY_MIN:-30}"
STEADY_AUTOSIZE="${STEADY_AUTOSIZE:-1}"       # 1: 按实测 RPS 自动放大请求数，尽量单块跑满
STEADY_MAX_CHUNKS="${STEADY_MAX_CHUNKS:-0}"   # >0 时稳态最多跑多少块（安全阀）
SLEEP_BETWEEN="${SLEEP_BETWEEN:-5}"           # 每轮/每块之间等待秒数
# 探测上限。⚠️ 别按 256 封顶：券商 A 档（2K/256）实测 DeepSeek c400 / GLM c500，
# 本项目 1K/512 更短且判定用 P90，短档很可能 ≥512。
PROBE_MAX="${PROBE_MAX:-512}"                 # 探测并发上限（探测起点由挂机驱动 xb_auto.sh 按档位给）
# 挂机自动化不在本脚本里实现——本脚本的 --auto 会转交给同目录的 xb_auto.sh

# ======================= 入参解析（--report / --check-json / --auto 位置无关）=======================
TIER=""; CONC=""; PHASE="probe"
DRY=0; REPORT=0; PROMPTS="${PROMPTS:-}"; REPEAT="${REPEAT:-}"; TARGET_MIN="${TARGET_MIN:-0}"
CHECK_FILE=""; MODE="normal"; AUTO_TIERS_ARG=""
_seen_report=0; _seen_check=0

_argv=("$@")
for (( _i=0; _i<${#_argv[@]}; _i++ )); do
  case "${_argv[_i]}" in
    --report)     MODE="report"; _seen_report=1 ;;
    --check-json) MODE="checkjson"; _seen_check=1; CHECK_FILE="${_argv[_i+1]:-}" ;;
    --auto)       MODE="auto"; [[ -n "${_argv[_i+1]:-}" && "${_argv[_i+1]:0:1}" != "-" ]] && AUTO_TIERS_ARG="${_argv[_i+1]}" ;;
  esac
done

# 互斥校验：--report / --check-json 不能混用（否则后者会静默覆盖 MODE）
if (( _seen_report == 1 && _seen_check == 1 )); then
  echo "错误: --report 与 --check-json 不能同时使用" >&2; exit 2
fi

# 挂机模式：交给同目录的 xb_auto.sh（逻辑只实现一份），其余参数原样转发（--plan / 档位列表等）
if [[ "$MODE" == "auto" ]]; then
  if [[ ! -f "$SCRIPT_DIR/xb_auto.sh" ]]; then
    echo "错误: 找不到 $SCRIPT_DIR/xb_auto.sh（挂机驱动）" >&2; exit 2
  fi
  _fwd=()
  for _a in "$@"; do [[ "$_a" == "--auto" ]] || _fwd+=("$_a"); done
  echo "[xb_run] --auto → 转交挂机驱动 xb_auto.sh ${_fwd[*]:-（全部档位）}"
  exec bash "$SCRIPT_DIR/xb_auto.sh" "${_fwd[@]}"
fi

if [[ "$MODE" == "report" ]]; then
  for a in "$@"; do
    case "$a" in
      --report) ;;
      -*)  echo "错误: --report 不能与其他选项混用（收到 $a）" >&2; exit 2 ;;
      *)   echo "错误: --report 不需要档位/并发参数（收到 $a）" >&2; exit 2 ;;
    esac
  done
  REPORT=1
fi

# 结果 JSON 字段预检：bash xb_run.sh --check-json <result.json>
if [[ "$MODE" == "checkjson" ]]; then
  JF="$CHECK_FILE"
  if [[ ! -f "$JF" ]]; then
    echo "用法: bash $(basename "$0") --check-json <result.json>" >&2; exit 2
  fi
  "$PYTHON_BIN" - "$JF" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
need = [("p90_ttft_ms",), ("p90_tpot_ms",), ("p90_e2el_ms",),
        ("median_ttft_ms", "p50_ttft_ms"), ("median_tpot_ms", "p50_tpot_ms"),
        ("mean_ttft_ms",), ("mean_tpot_ms",), ("output_throughput",),
        ("request_throughput",), ("input_throughput",),
        ("completed",), ("failed",), ("num_prompts",), ("Benchmark duration (s)",)]
miss = 0
print("字段检查（xb_run.sh 需要这些键）：")
for keys in need:
    hit = next((k for k in keys if d.get(k) is not None), None)
    if hit:
        print("  OK    " + " | ".join(keys) + "   (实际键: %s = %s)" % (hit, d[hit]))
    else:
        print("  MISS  " + " | ".join(keys)); miss += 1
print()
print("JSON 实际包含的键：")
print("  " + ", ".join(sorted(d.keys())))
print()
if miss == 0:
    print("结论: 字段齐全，xb_run.sh 可直接判定。")
elif miss <= 2:
    print("结论: 缺 %d 个字段 → 判定可能变成「无法判定」，请在 xb_run.sh 顶部 PY_EXTRACT 里补上实际键名。" % miss)
else:
    print("结论: 缺 %d 个字段 → 大概率是启动命令没带 --metric-percentiles 50,90,99 / --percentile-metrics ttft,tpot,itl,e2el，先补这两个参数再跑。" % miss)
PYEOF
  exit 0
fi

if [[ "$MODE" == "normal" ]]; then
  TIER="${1:-}"; CONC="${2:-}"
  if [[ -z "$TIER" || -z "$CONC" ]]; then
    sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 2
  fi
  shift 2
  while (( $# )); do
    case "$1" in
      --probe)    PHASE="probe" ;;
      --refine)   PHASE="refine" ;;
      --formal)   PHASE="formal" ;;
      --warmup)   PHASE="warmup" ;;
      --steady)   PHASE="steady" ;;
      --dry-run)  DRY=1 ;;
      --no-reset) RESET_ENABLE=0 ;;
      --prompts)  PROMPTS="${2:-}"; shift ;;
      --repeat)   REPEAT="${2:-}"; shift ;;
      --target-min) TARGET_MIN="${2:-0}"; shift ;;
      *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
    shift
  done
  if ! [[ "$CONC" =~ ^[0-9]+$ ]] || (( CONC < 1 )); then
    echo "错误: 并发必须为正整数" >&2; exit 2
  fi
fi

POINTS="$OUT_ROOT/points.tsv"

# Ctrl-C / 异常退出时清掉临时文件（append_point 用的中转文件）
trap 'rm -f "$OUT_ROOT"/.points.append.* 2>/dev/null' EXIT INT TERM

# 取同档同并发的实测 RPS：优先同阶段记录，取最近 3 次有效值的均值（抗单次抖动），
# 并返回引用值/条数/最后时间戳/是否跨阶段，便于追溯。
last_rps() {   # $1=tier $2=conc $3=phase(可选)
  awk -F'\t' -v t="$1" -v c="$2" -v p="${3:-}" '
    NR>1 && $2==t && $3==c && $15+0>0 { n++; ts[n]=$1; v[n]=$15+0; ph[n]=$4 }
    END{
      if (n==0) exit
      k=0; s=0; last=""; scope="同阶段"
      if (p!="") { for (i=n; i>=1 && k<3; i--) if (ph[i]==p) { s+=v[i]; k++; if(last=="") last=ts[i] } }
      if (k==0) { scope="跨阶段"; for (i=n; i>=1 && k<3; i--) { s+=v[i]; k++; if(last=="") last=ts[i] } }
      printf "%.4f|%d|%s|%s\n", s/k, k, last, scope
    }' "$POINTS" 2>/dev/null
}

# ======================= 汇总报表（--report）=======================
if (( REPORT == 1 )); then
  if [[ ! -s "$POINTS" ]]; then echo "还没有数据: $POINTS" >&2; exit 1; fi
  REPORT_MD="$OUT_ROOT/report.md"
  {
    echo "# 推理服务 · 压测点汇总（方案 §6.1.4 口径）"
    echo ""
    echo "- 锚定: TTFT P90 按档 5/5/10/15/20/30/40 s；TPOT P90 全档 ${TPOT_ANCHOR_MS} ms；成功率 >= ${SUCCESS_RATE_MIN}%"
    echo "- 判定只看 P90 双达标 + 成功率；**30 分钟稳定 / OOM 需人工确认**"
    echo "- 更新时间: $(date '+%Y-%m-%d %H:%M:%S')"
    echo ""
    echo "| 档位 | 并发 | 阶段 | 轮数 | TTFT P90 mean/max/min | TPOT P90 mean/max/min | Output TPS | Requests/s | 成功率 min(%) | 判定 |"
    echo "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"
    awk -F'\t' '
    BEGIN { split("1K 4K 16K 32K 64K 128K 256K", a, " "); for (i in a) ord[a[i]] = i }
    NR>1 {
      k=$2 FS $3 FS $4; grp[k]=1; tier[k]=$2; conc[k]=$3; ph[k]=$4; n[k]++;
      if ($11 ~ /^-?[0-9]+([.][0-9]+)?$/) { s11[k]+=$11; c11[k]++; if(c11[k]==1||$11>x11[k])x11[k]=$11; if(c11[k]==1||$11<m11[k])m11[k]=$11 }
      if ($12 ~ /^-?[0-9]+([.][0-9]+)?$/) { s12[k]+=$12; c12[k]++; if(c12[k]==1||$12>x12[k])x12[k]=$12; if(c12[k]==1||$12<m12[k])m12[k]=$12 }
      if ($14 ~ /^-?[0-9]+([.][0-9]+)?$/) { s14[k]+=$14; c14[k]++ }
      if ($15 ~ /^-?[0-9]+([.][0-9]+)?$/) { s15[k]+=$15; c15[k]++ }
      if ($17 ~ /^-?[0-9]+([.][0-9]+)?$/) { if(c17[k]++==0||$17<min17[k])min17[k]=$17 }
      if ($21 == "不达标") bad[k]=1;
      if ($21 == "无法判定") nd[k]=1;
    }
    END {
      for (k in grp) {
        o = ord[tier[k]] ? ord[tier[k]] : 99;
        printf "%02d| %s | %s | %s | %d | %s | %s | %s | %s | %s | %s |\n", o,
          tier[k], conc[k], ph[k], n[k],
          (c11[k] ? sprintf("%.0f / %.0f / %.0f", s11[k]/c11[k], x11[k], m11[k]) : "-"),
          (c12[k] ? sprintf("%.1f / %.1f / %.1f", s12[k]/c12[k], x12[k], m12[k]) : "-"),
          (c14[k] ? sprintf("%.0f", s14[k]/c14[k]) : "-"),
          (c15[k] ? sprintf("%.2f", s15[k]/c15[k]) : "-"),
          (c17[k] ? sprintf("%.3f", min17[k]) : "-"),
          (bad[k] ? "有不达标轮" : (nd[k] ? "有无法判定轮" : "达标"));
      }
    }' "$POINTS" | sort -t'|' -k1,1n -k3,3n | sed 's/^[0-9][0-9]*//'
    echo ""
    echo "> 原始逐轮明细: \`$POINTS\`（「轮数」含字段不全的行；均值/极值只按字段齐全的行算；「无法判定」= 结果 JSON 缺字段）"
  } > "$REPORT_MD"
  cat "$REPORT_MD"
  echo ""
  echo "报表已写入: $REPORT_MD"
  exit 0
fi

# ======================= 档位解析与计划 =======================
TIER_TOTAL=""; TIER_OUT=""; TIER_GROUP=""; TIER_ANCHOR=""
for entry in "${TIERS[@]}"; do
  IFS=: read -r n total out group anchor <<< "$entry"
  if [[ "$n" == "$TIER" ]]; then
    TIER_TOTAL="$total"; TIER_OUT="$out"; TIER_GROUP="$group"; TIER_ANCHOR="$anchor"; break
  fi
done
if [[ -z "$TIER_TOTAL" ]]; then
  echo "错误: 未知档位 '$TIER'（可选: ${TIERS[@]%%:*}）" >&2; exit 2
fi
if [[ "$TIER_GROUP" == "pc90" ]]; then
  TIER_PREFIX=$(( TIER_TOTAL * PREFIX_PCT / 100 ))
  TIER_SUFFIX=$(( TIER_TOTAL - TIER_PREFIX ))
else
  TIER_PREFIX=0
  TIER_SUFFIX="$TIER_TOTAL"
fi

case "$PHASE" in
  probe|refine) N=$(( CONC * PROBE_MULT ));       DEF_REPEAT=1 ;;
  formal)       N=$(( CONC * FORMAL_MULT ));      DEF_REPEAT=$FORMAL_ROUNDS ;;
  warmup)       N=$(( CONC * WARMUP_MULT ));      DEF_REPEAT=1 ;;
  steady)       N=$(( CONC * FORMAL_MULT ));      DEF_REPEAT=1 ;;
  *) echo "错误: 未知阶段 $PHASE" >&2; exit 2 ;;
esac
(( N < 1 )) && N=1

# --target-min: 用同档同阶段实测 RPS 反算请求数
if (( TARGET_MIN > 0 )); then
  rps="$(awk -F'\t' -v t="$TIER" -v p="$PHASE" 'NR>1 && $2==t && $4==p && $15+0>0 {v=$15} END{if(v!="")printf "%.4f", v}' "$POINTS" 2>/dev/null)"
  if [[ -n "${rps:-}" ]]; then
    N="$(awk -v r="$rps" -v s="$(( TARGET_MIN * 60 ))" -v f="$N" 'BEGIN{n=int(r*s*1.15); m=(f>n?f:n); if(m<1)m=1; printf "%d", m}')"
    echo "[计划] 目标时长 ${TARGET_MIN}min：实测 RPS=$rps → num_prompts=$N"
  else
    echo "[计划] 无同档同阶段实测 RPS，先用 num_prompts=$N 跑一块标定，下一块按实测 RPS 自动放大"
  fi
fi
[[ -n "$PROMPTS" ]] && N="$PROMPTS"
[[ -n "$REPEAT" ]] && DEF_REPEAT="$REPEAT"

# 粗略时长预估（有同档同并发实测 RPS 时）——长档位跑之前先知道大概要等多久
_est_info="$(last_rps "$TIER" "$CONC" "$PHASE")"
if [[ -n "$_est_info" ]]; then
  IFS='|' read -r _erps _ecnt _ets _escope <<< "$_est_info"
  _est="$(awk -v n="$N" -v r="$_erps" 'BEGIN{if(r>0) printf "%.1f", n/r/60}')"
  if [[ -n "$_est" ]]; then
    echo "[计划] 单块预计 ≈ ${_est} 分钟（num_prompts=$N ÷ 实测 RPS=$_erps，$_escope）｜正式 $FORMAL_ROUNDS 轮约 $(awk -v e="$_est" -v k="$FORMAL_ROUNDS" 'BEGIN{printf "%.0f", e*k}') 分钟"
  fi
fi

# ======================= 自检 =======================
if [[ ! -f "$BENCH_SH" ]]; then
  echo "错误: 找不到压测脚本 BENCH_SH=$BENCH_SH" >&2
  echo "      解决办法（二选一）:" >&2
  echo "        a) 把 run_vllm_bench.sh 放到和 xb_run.sh 同一目录（$SCRIPT_DIR）" >&2
  echo "        b) 用 BENCH_SH=/实际路径/run_vllm_bench.sh bash xb_run.sh ..." >&2
  echo "      --- 帮你找一下 ---" >&2
  echo "      同目录下的 .sh:" >&2
  if compgen -G "$SCRIPT_DIR/*.sh" >/dev/null 2>&1; then
    ls -1 "$SCRIPT_DIR"/*.sh | sed 's/^/        /' >&2
  else
    echo "        (无)" >&2
  fi
  for _d in "$SCRIPT_DIR/.."; do
    [[ -d "$_d" ]] || continue
    _hit="$(find "$_d" -maxdepth 3 -name '*bench*.sh' ! -name 'xb_*' 2>/dev/null | head -5)"
    [[ -n "$_hit" ]] && { echo "      在 $_d 附近找到:" >&2; printf '%s\n' "$_hit" | sed 's/^/        /' >&2; }
  done
  exit 2
fi
if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
  echo "错误: 找不到 $PYTHON_BIN（解析结果 JSON 需要，可用 PYTHON_BIN 指定）" >&2
  exit 2
fi

# MODEL 是绝对路径却不存在 → 基本可以断定是"变量没传进来"（外壳漏了 export / 续行断了）
if [[ "$DRY" == 0 && "$MODEL" == /* && ! -e "$MODEL" && "${MODEL_LENIENT:-0}" != "1" ]]; then
  echo "错误: MODEL=$MODEL 不存在（本地 tokenizer 路径）" >&2
  echo "      常见原因: 环境变量没生效 —— 用 export 分行写，别用 '\\' 续行（续行断了赋值就丢了）" >&2
  echo "      确认命令: export BASE_URL=... ; export MODEL=... ; export SERVED_MODEL_NAME=..." >&2
  echo "      放行（比如 MODEL 是 HF 仓库名）: MODEL_LENIENT=1 bash xb_run.sh ..." >&2
  exit 2
fi

# 服务连通性与模型名预检（只提示不中止；模型名不一致是最常见的 400/404 来源）
check_service() {
  command -v curl >/dev/null 2>&1 || return 0
  local resp ids
  resp="$(curl -s --noproxy '*' -m 10 "$BASE_URL/v1/models" 2>/dev/null)"
  if [[ -z "$resp" ]]; then
    echo "  [预检] ⚠️ 取不到 $BASE_URL/v1/models（服务不可达或该接口不开放）—— 继续，但请确认地址"
    return 0
  fi
  ids="$(printf '%s' "$resp" | "$PYTHON_BIN" -c 'import json,sys
try:
    d=json.load(sys.stdin)
    print(" ".join(m.get("id","") for m in d.get("data",[])))
except Exception:
    print("")' 2>/dev/null)"
  if [[ -z "$ids" ]]; then
    echo "  [预检] ⚠️ /v1/models 返回无法解析，跳过模型名校验"
    return 0
  fi
  if [[ -n "$SERVED_MODEL_NAME" ]]; then
    if [[ " $ids " == *" $SERVED_MODEL_NAME "* ]]; then
      echo "  [预检] OK 服务端模型名匹配: $SERVED_MODEL_NAME"
    else
      echo "  [预检] ⚠️ SERVED_MODEL_NAME='$SERVED_MODEL_NAME' 不在服务端模型列表里！"
      echo "         服务端实际可选: $ids"
      echo "         → 请用上面某个 id 原文（大小写/连字符都要一致），否则请求会被拒"
    fi
  else
    echo "  [预检] 服务端模型: $ids（未设 SERVED_MODEL_NAME，将把 --model 的路径原样当模型名发出去）"
  fi
  return 0
}

# ======================= 结果 JSON 解析 =======================
# 数值格式化（空值 → "/"）
fmt1() { [[ -z "${1:-}" ]] && { printf '/'; return; }; awk -v v="$1" 'BEGIN{printf "%.1f", v+0}'; }
fmt2() { [[ -z "${1:-}" ]] && { printf '/'; return; }; awk -v v="$1" 'BEGIN{printf "%.2f", v+0}'; }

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

def num(v):
    try:
        return float(v)
    except Exception:
        return 0.0

# 本版 vllm 的 JSON 用 "duration"（不是 "Benchmark duration (s)"），且没有 input_throughput
dur = num(g("duration", "Benchmark duration (s)"))
tin = g("total_input_tokens")
input_tps = g("input_throughput")
if input_tps == "" and tin != "" and dur > 0:
    input_tps = tin / dur          # 用 总输入 / 时长 兜底

order = [
    ("p90_ttft_ms",),
    ("p90_tpot_ms",),
    ("p90_e2el_ms",),
    ("median_ttft_ms", "p50_ttft_ms"),
    ("median_tpot_ms", "p50_tpot_ms"),
    ("mean_ttft_ms",),
    ("mean_tpot_ms",),
    ("output_throughput",),
    ("request_throughput",),
    ("__INPUT_TPS__",),
    ("completed",),
    ("failed",),
    ("num_prompts",),
    ("__DURATION__",),
    ("total_input_tokens",),
    ("total_output_tokens",),
]
vals = []
for keys in order:
    if keys == ("__INPUT_TPS__",):
        vals.append("" if input_tps == "" else ("%g" % input_tps)); continue
    if keys == ("__DURATION__",):
        vals.append("" if dur <= 0 else ("%g" % dur)); continue
    v = g(*keys)
    vals.append("" if v == "" else str(v))
print("\x1f".join(vals))
'

# ======================= 清缓存（硬门禁）=======================
# 候选端点：显式 RESET_URL 优先；否则自动试 vLLM / SGLang 两种
# 候选端点：显式 RESET_URL 优先；否则自动试 vLLM / SGLang 两种。
# 带 RESET_QUERY（如 timeout=30）时，**先试带参数的**（SGLang 繁忙返 400，带 timeout 会等 idle），再退回不带参数的。
emit_reset_url() {
  local u="$1" q=""
  [[ -n "$RESET_QUERY" ]] && q="?${RESET_QUERY}"
  if [[ -z "$q" ]]; then printf '%s\n' "$u"; return; fi
  if [[ "$u" == *"?"* ]]; then
    echo "  [reset] 提示: RESET_URL 已自带查询串，本次忽略 RESET_QUERY=$RESET_QUERY" >&2
    printf '%s\n' "$u"
  else
    printf '%s\n' "${u}${q}"
    printf '%s\n' "$u"
  fi
}
reset_candidates() {
  if (( DRY )); then echo "(offline)"; return 0; fi
  local base="${BASE_URL%/}"
  if [[ -n "$RESET_URL" ]]; then emit_reset_url "$RESET_URL"; return; fi
  emit_reset_url "${base}/reset_prefix_cache"   # vLLM（需 VLLM_SERVER_DEV_MODE=1）
  emit_reset_url "${base}/flush_cache"          # SGLang（不空闲返 400）
}

# 判定清缓存响应码：$1=code -> 0 成功 / 1 失败
# 200/204 = 标准成功；其它 2xx（如 206 Partial Content）还要再看响应体（见 reset_body_verdict）
reset_code_ok() {
  local code="$1"
  [[ "$code" =~ ^2[0-9][0-9]$ ]] || return 1
  if [[ "$code" == "200" || "$code" == "204" ]]; then return 0; fi
  if [[ "${RESET_STRICT:-0}" == "1" ]]; then
    echo "  [reset]   HTTP $code 不是 200/204，RESET_STRICT=1 → 视为失败"
    return 1
  fi
  return 0
}

# router 的 worker 类型映射（只取一次）
reset_worker_map() {
  [[ -n "${_RESET_WORKER_MAP:-}" ]] && { printf '%s' "$_RESET_WORKER_MAP"; return; }
  local j=""
  command -v curl >/dev/null 2>&1 && j="$(curl -s --noproxy '*' -m 10 "${BASE_URL%/}/workers" 2>/dev/null)"
  [[ -n "$j" ]] && _RESET_WORKER_MAP="$j"
  printf '%s' "${_RESET_WORKER_MAP:-}"
}

# 解析 flush 响应体 → 输出 "verdict<TAB>detail"，verdict ∈ OK|IGNORE|FATAL|UNKNOWN
# PD 分离要点：router 返回 206 + {"status":"partial_success","failed":[{"worker":...}]}
#   · 失败项全属 RESET_IGNORE_TYPES（默认 decode）或 RESET_IGNORE_WORKERS 白名单 → IGNORE（放行）
#   · 有 prefill（或未知类型）失败 → FATAL（重试/中止）
reset_body_verdict() {
  "$PYTHON_BIN" - "$1" "$(reset_worker_map)" "${RESET_IGNORE_TYPES:-decode}" "${RESET_IGNORE_WORKERS:-}" "${RESET_REQUIRE_ALL:-0}" <<'PYEOF'
import json, sys
body_s, map_s, ig_types_s, ig_workers_s, require_all = sys.argv[1:6]
try:
    b = json.loads(body_s)
except Exception:
    print("UNKNOWN\t响应体不是 JSON"); raise SystemExit
if not isinstance(b, dict) or "status" not in b:
    print("UNKNOWN\t响应体无 status 字段"); raise SystemExit

typemap = {}
try:
    for w in json.loads(map_s).get("workers", []):
        typemap[str(w.get("url", "")).rstrip("/")] = w.get("worker_type", "?")
except Exception:
    pass
ig_types = set(t for t in ig_types_s.replace(",", " ").split() if t)
ig_workers = [w for w in ig_workers_s.replace(",", " ").split() if w]

failed = b.get("failed") or []
urls = []
for f in failed:
    urls.append(str(f.get("worker", "")) if isinstance(f, dict) else str(f))
total = b.get("total_http_workers", b.get("total_workers", "?"))
flushed = b.get("workers_flushed", "?")

if not urls:
    print("OK\t%s/%s worker 已清（status=%s）" % (flushed, total, b.get("status")))
    raise SystemExit

bad, skipped = [], []
for u in urls:
    t = typemap.get(u.rstrip("/"), "?")
    if require_all == "1":
        bad.append("%s(%s)" % (u, t)); continue
    if t in ig_types or any(k and k in u for k in ig_workers):
        skipped.append("%s(%s)" % (u, t))
    else:
        bad.append("%s(%s)" % (u, t))
if bad:
    print("FATAL\t%s/%s 已清；未清成功且不可忽略: %s" % (flushed, total, ", ".join(bad)))
    raise SystemExit
print("IGNORE\t%s/%s 已清；跳过可容忍类型: %s" % (flushed, total, ", ".join(skipped)))
PYEOF
}

reset_cache() {
  (( RESET_ENABLE == 1 )) || { echo "  [reset] 已关闭（RESET_ENABLE=0）"; return 0; }

  local ok=1 url code code2 attempt a resp body resp2 body2 v verdict detail v2 verdict2 detail2
  if [[ -n "$RESET_CMD" ]]; then
    a=0
    while (( a < RESET_RETRY )); do
      a=$(( a + 1 ))
      if bash -c "$RESET_CMD" >/dev/null 2>&1; then
        echo "  [reset] 自定义命令 OK（第 $a/$RESET_RETRY 次）"; ok=0; break
      fi
      echo "  [reset] 自定义命令失败（第 $a/$RESET_RETRY 次）: $RESET_CMD"
      (( a < RESET_RETRY )) && sleep "$RESET_RETRY_SLEEP"
    done
  elif ! command -v curl >/dev/null 2>&1; then
    echo "  [reset] ❌ 没有 curl，且未设置 RESET_CMD"
  else
    while IFS= read -r url; do
      [[ -z "$url" ]] && continue
      attempt=0
      while (( attempt < RESET_RETRY )); do
        attempt=$(( attempt + 1 ))
        # 一次请求同时拿 body 与状态码（避免 flush 打两次）
        resp="$(curl -s --noproxy '*' -w $'\n%{http_code}' -X POST "$url" --max-time "$RESET_TIMEOUT" 2>/dev/null)"
        code="${resp##*$'\n'}"; body="${resp%$'\n'*}"
        code="${code:-000}"
        if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
          v="$(reset_body_verdict "$body")"
          verdict="${v%%$'\t'*}"; detail="${v#*$'\t'}"
          case "$verdict" in
            OK)
              echo "  [reset] POST $url -> $code OK（$detail，第 $attempt/$RESET_RETRY 次）"; ok=0; break ;;
            IGNORE)
              echo "  [reset] POST $url -> $code 部分清理，按配置容忍：$detail"
              echo "  [reset]    （已确认口径：D/decode 侧 radix 缓存不参与本次 TTFT/最大并发判定，故放行）"
              ok=0; break ;;
            FATAL)
              echo "  [reset] $url -> $code，$detail（第 $attempt/$RESET_RETRY 次）" ;;
            *)
              echo "  [reset] POST $url -> $code（$detail；2xx 视为成功，第 $attempt/$RESET_RETRY 次）"; ok=0; break ;;
          esac
        else
          # 非 2xx：有些部署只吃 GET
          resp2="$(curl -s --noproxy '*' -w $'\n%{http_code}' -X GET "$url" --max-time "$RESET_TIMEOUT" 2>/dev/null)"
          code2="${resp2##*$'\n'}"; body2="${resp2%$'\n'*}"
          code2="${code2:-000}"
          if [[ "$code2" =~ ^2[0-9][0-9]$ ]]; then
            v2="$(reset_body_verdict "$body2")"
            verdict2="${v2%%$'\t'*}"; detail2="${v2#*$'\t'}"
            if [[ "$verdict2" == "OK" || "$verdict2" == "IGNORE" || "$verdict2" == "UNKNOWN" ]]; then
              echo "  [reset] GET $url -> $code2 OK（POST 返 $code；$detail2）"; ok=0; break
            fi
          fi
          echo "  [reset] $url -> POST=$code GET=$code2（第 $attempt/$RESET_RETRY 次）"
        fi
        (( attempt < RESET_RETRY )) && sleep "$RESET_RETRY_SLEEP"
      done
      (( ok == 0 )) && break
    done < <(reset_candidates)
  fi

  (( ok == 0 )) && return 0

  if (( RESET_IGNORE_ERROR == 1 )); then
    echo "  [reset] ⚠️⚠️ 清理失败，但 RESET_IGNORE_ERROR=1 → 继续执行"
    echo "  [reset] ⚠️⚠️ 本轮数据可能命中上一轮残留缓存，【不可用于交付】，仅供调试排查！"
    return 0
  fi
  echo "  [reset] ❌ 清理失败（每个候选已试 $RESET_RETRY 次），请确认："
  echo "           · vLLM  : POST /reset_prefix_cache（需服务端 VLLM_SERVER_DEV_MODE=1；"
  echo "                     PD 分离挂 connector 时加 RESET_QUERY=reset_external=true）"
  echo "           · SGLang: POST /flush_cache（不空闲会 400，可 RESET_QUERY=timeout=30）"
  echo "           · 其他平台/自定义接口: RESET_URL=... 或 RESET_CMD=\"...\""
  echo "           · 拿到 4xx/5xx 时先手工看一眼: curl -i -X POST \"<URL>\"（响应体常有线索）"
  echo "           · 注意: vLLM 该接口返回 2xx 也可能没真清干净（block 仍被占用时照样 200）"
  echo "           · 想加大重试: RESET_RETRY=5 RESET_RETRY_SLEEP=5"
  return 1
}

# ======================= 单次调用 =======================
run_once() {
  local rep="$1"
  local run_name="${TIER}_${PHASE}_c${CONC}_n${N}_r${rep}_$(date +%Y%m%d_%H%M%S)"
  local run_dir="$OUT_ROOT/$run_name"
  local call_log="$OUT_ROOT/$run_name.log"
  RB_EXIT=0; RB_JSON=""

  echo ""
  echo "------------------------------------------------------------------"
  echo "[$TIER][$PHASE] 并发=$CONC num_prompts=$N 第 $rep/$DEF_REPEAT 轮"
  echo "  服务: $BASE_URL$ENDPOINT（backend=$BACKEND，served-model-name=${SERVED_MODEL_NAME:-跟随 --model}，temp=$TEMPERATURE）"
  echo "  总输入=$TIER_TOTAL（前缀=$TIER_PREFIX + 后缀=$TIER_SUFFIX）输出=$TIER_OUT 锚定 TTFT<=${TIER_ANCHOR}ms TPOT<=${TPOT_ANCHOR_MS}ms"
  echo "  run: $run_name"

  # 组装要透传给下层脚本的额外参数（served-model-name / BENCH_ARGS）
  BENCH_EXTRA=()
  [[ -n "$SERVED_MODEL_NAME" ]] && BENCH_EXTRA+=( --served-model-name "$SERVED_MODEL_NAME" )
  if [[ -n "$BENCH_ARGS" ]]; then
    read -r -a _ba <<< "$BENCH_ARGS"
    BENCH_EXTRA+=( "${_ba[@]}" )
  fi

  if (( DRY == 1 )); then
    echo "  [dry-run] CONCURRENCY_START=$CONC CONCURRENCY_END=$CONC NUM_PROMPTS=$N RANDOM_INPUT_LEN=$TIER_SUFFIX RANDOM_PREFIX_LEN=$TIER_PREFIX RANDOM_OUTPUT_LEN=$TIER_OUT"
    echo "  [dry-run] ENDPOINT=$ENDPOINT BACKEND=$BACKEND TTFT_ANCHOR_MS=$TIER_ANCHOR TPOT_ANCHOR_MS=$TPOT_ANCHOR_MS REPEAT=1 bash $BENCH_SH ${BENCH_EXTRA[*]}"
    echo "  [dry-run] 清缓存候选端点: $(reset_candidates | tr '\n' ' ')"
    return 0
  fi

  mkdir -p "$run_dir"   # dry-run 之后才建目录：保证 --dry-run 真正零副作用

  # —— 清缓存硬门禁：不清干净不发压 ——
  if ! reset_cache; then
    echo "  ⛔ 前缀缓存未清成功，本次调用取消（SEED 固定，带残留跑出来的数不可用）" >&2
    RB_EXIT=99
    return 1
  fi

  local -a bench_cmd=( bash "$BENCH_SH" )
  (( ${#BENCH_EXTRA[@]} > 0 )) && bench_cmd+=( "${BENCH_EXTRA[@]}" )
  if (( BENCH_TIMEOUT > 0 )) && command -v timeout >/dev/null 2>&1; then
    bench_cmd=( timeout --kill-after=30 "$BENCH_TIMEOUT" "${bench_cmd[@]}" )
  fi

  CONCURRENCY_START="$CONC" CONCURRENCY_STEP=1 CONCURRENCY_END="$CONC" \
  NUM_PROMPTS="$N" \
  RANDOM_INPUT_LEN="$TIER_SUFFIX" RANDOM_PREFIX_LEN="$TIER_PREFIX" RANDOM_OUTPUT_LEN="$TIER_OUT" \
  ENDPOINT="$ENDPOINT" BACKEND="$BACKEND" \
  TTFT_ANCHOR_MS="$TIER_ANCHOR" TPOT_ANCHOR_MS="$TPOT_ANCHOR_MS" SUCCESS_RATE_MIN="$SUCCESS_RATE_MIN" \
  REPEAT=1 SEED="$SEED" TEMPERATURE="$TEMPERATURE" \
  BASE_URL="$BASE_URL" MODEL="$MODEL" \
  OUT_ROOT="$OUT_ROOT" RUN_NAME="$run_name" MIRROR_LOG=0 SLEEP_BETWEEN=0 \
  "${bench_cmd[@]}" > "$call_log" 2>&1
  RB_EXIT=$?

  if (( RB_EXIT != 0 )); then
    echo "  ⚠️ 压测脚本退出码 $RB_EXIT（= 有轮次失败，如 503/超时；不是脚本崩溃），详见 $call_log"
  fi
  RB_JSON="$(ls -1t "$run_dir"/results/*.json 2>/dev/null | head -1)"
  [[ -z "$RB_JSON" ]] && echo "  ⚠️ 未找到结果 JSON: $run_dir/results/"
  return 0
}

# ======================= 记账 =======================
init_points() {
  [[ -s "$POINTS" ]] && return 0
  mkdir -p "$OUT_ROOT"
  printf '%s\n' "ts	tier	conc	phase	rep	num_prompts	prefix_len	suffix_len	output_len	exit	ttft_p90	tpot_p90	e2el_p90	out_tps	rps	in_tps	succ_pct	completed	failed	duration_s	meets" > "$POINTS"
}

append_point() {
  local rep="$1"
  # dry-run 不落盘，否则空指标行会污染 --report 的统计与判定
  if (( DRY == 1 )); then
    echo "  (dry-run 不写 points.tsv)"
    return 0
  fi

  local m ttft p90t p90e t50 p50t mean_t mean_p otp rps itp comp fail tnp dur tin tout
  local APPEND_TMP="$OUT_ROOT/.points.append.$$"
  m="$("$PYTHON_BIN" -c "$PY_EXTRACT" "$RB_JSON" 2>/dev/null)"
  IFS=$'\x1f' read -r ttft p90t p90e t50 p50t mean_t mean_p otp rps itp comp fail tnp dur tin tout <<< "$m"

  local succ=""
  if [[ -n "$comp" && -n "$fail" ]]; then
    succ="$(awk -v c="$comp" -v f="$fail" 'BEGIN{t=c+f; if(t>0) printf "%.3f", 100*c/t}')"
  elif [[ -n "$comp" && -n "$tnp" ]]; then
    succ="$(awk -v c="$comp" -v f="$tnp" 'BEGIN{if(f>0) printf "%.3f", 100*c/f}')"
  fi

  # 判定：TTFT P90 + TPOT P90 + 成功率（30min / OOM 人工）
  local judged missing=""
  [[ -z "$ttft" ]] && missing="${missing}p90_ttft_ms "
  [[ -z "$p90t" ]] && missing="${missing}p90_tpot_ms "
  [[ -z "$succ" ]] && missing="${missing}completed/failed(num_prompts) "
  if [[ -n "$missing" ]]; then
    judged="无法判定"
  elif awk -v a="$ttft" -v b="$TIER_ANCHOR" -v c="$p90t" -v d="$TPOT_ANCHOR_MS" -v s="$succ" -v sm="$SUCCESS_RATE_MIN" \
       'BEGIN{exit !(a<=b && c<=d && s>=sm)}'; then
    judged="达标"
  else
    judged="不达标"
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date '+%m-%d %H:%M:%S')" "$TIER" "$CONC" "$PHASE" "$rep" "$N" \
    "$TIER_PREFIX" "$TIER_SUFFIX" "$TIER_OUT" "$RB_EXIT" \
    "$ttft" "$p90t" "$p90e" "$otp" "$rps" "$itp" "$succ" "$comp" "$fail" "$dur" "$judged" >> "$APPEND_TMP"
  # 加锁追加（有 flock 就用；没有则退化为直接追加）——防将来并行跑不同档时行交错
  if command -v flock >/dev/null 2>&1; then
    { flock 9; cat "$APPEND_TMP" >> "$POINTS"; } 9>>"$POINTS.lock"
    rm -f "$APPEND_TMP"
  else
    cat "$APPEND_TMP" >> "$POINTS"; rm -f "$APPEND_TMP"
  fi

  # 参数注入校验：结果 JSON 里的 num_prompts 与传进去的不一致 → 说明子脚本没接收该环境变量
  if [[ -n "$tnp" && "$tnp" != "$N" ]]; then
    echo "  ⚠️ 参数注入校验：期望 num_prompts=$N，结果 JSON 里是 $tnp"
    echo "     说明 run_vllm_bench.sh 可能没读取 NUM_PROMPTS（或它把 --num-warmups 也算进去了）→ 请核对"
  fi

  if [[ -n "$missing" ]]; then
    echo "  ⚠️ 结果 JSON 缺字段: ${missing}"
    echo "     文件: $RB_JSON"
    if [[ -s "$RB_JSON" ]]; then
      echo -n "     实际键: "
      "$PYTHON_BIN" -c 'import json,sys; print(", ".join(sorted(json.load(open(sys.argv[1])).keys()))[:600])' "$RB_JSON" 2>/dev/null || echo "(读取失败)"
    fi
    echo "     → 本轮记为「无法判定」（不是性能不达标）。可先跑: bash xb_run.sh --check-json \"$RB_JSON\""
    echo "       若键名不同，改 xb_run.sh 顶部 PY_EXTRACT 的字段映射后重跑本点"
  fi
  if [[ "$PHASE" != "warmup" ]]; then
    echo "  → 判定: $judged  (TTFT P90=$(fmt1 "$ttft")ms / 锚定 ${TIER_ANCHOR}ms；TPOT P90=$(fmt1 "$p90t")ms / 锚定 ${TPOT_ANCHOR_MS}ms；成功率=${succ:-/}%)"
    echo "     输出吞吐=$(fmt1 "$otp") tok/s  RPS=$(fmt2 "$rps")  Input TPS=$(fmt1 "$itp")  时长=$(fmt1 "$dur")s"
    if [[ -n "$tin" && -n "$comp" && "${comp:-0}" != "0" ]]; then
      echo "     实际平均输入 $(awk -v a="$tin" -v b="$comp" 'BEGIN{printf "%.0f", a/b}') token/请求（按配置 ${TIER_TOTAL}；差额 = chat 模板开销）"
    fi
  else
    echo "  → 预热轮（不判定）TTFT P90=$(fmt1 "$ttft")ms TPOT P90=$(fmt1 "$p90t")ms 时长=$(fmt1 "$dur")s"
  fi
  MEETS="$judged"
}

# ======================= 下一步建议 =======================
suggest_next() {
  [[ -s "$POINTS" ]] || return 0
  local st
  st="$(awk -F'\t' -v t="$TIER" '
    NR>1 && $2==t && ($4=="probe"||$4=="refine") && $21=="达标" { if($3+0>ok) { ok=$3; okts=$1 } }
    NR>1 && $2==t && ($4=="probe"||$4=="refine") && $21=="不达标" { if(fail==0||$3+0<fail) { fail=$3; failts=$1 } }
    END{ printf "%d|%d|%s|%s", ok, fail, okts, failts }' "$POINTS")"
  local okc="${st%%|*}" rest="${st#*|}"
  local failc="${rest%%|*}" rest2="${rest#*|}"
  local okts="${rest2%%|*}" failts="${rest2##*|}"
  echo ""
  echo "  [下一步建议]  当前档位进度: 达标点=${okc:-无}${okts:+（$okts）}  首挂点=${failc:-无}${failts:+（$failts）}"
  echo "                （进度取自 points.tsv 全部历史；换模型/换平台请用新的 OUT_ROOT 另开一份）"
  if [[ "$MEETS" == "无法判定" ]]; then
    echo "    ⚠️ 本轮结果字段不全，先别推进："
    echo "      · 看该次的 results/*.json 有哪些字段；确认 vllm 版本是否支持 --metric-percentiles 90"
    echo "      · 若字段名不同，改 xb_run.sh 顶部的 PY_EXTRACT 字段映射后重跑本点"
    [[ -n "$failc" ]] && echo "      · 参考进度：上一个不达标点 = $failc"
  elif [[ "$MEETS" == "达标" ]]; then
    if [[ "$PHASE" == "probe" ]]; then
      local next=$(( CONC * 2 ))
      if (( failc == 0 )) && (( next <= PROBE_MAX )); then
        echo "    继续升序探测:      bash xb_run.sh $TIER $next"
      elif (( failc == 0 )); then
        echo "    已达探测上限 $PROBE_MAX（并发 $CONC 仍达标）："
        echo "      · 能确认平台还撑得住：PROBE_MAX=512 bash xb_run.sh $TIER $(( CONC * 2 ))"
        echo "      · 或直接定稿：bash xb_run.sh $TIER $CONC --formal   然后 --steady"
      else
        echo "    区间已夹住 [$okc, $failc]："
        local mid=$(( okc * 3 / 2 ))
        if (( mid > okc && mid < failc )); then
          echo "      bash xb_run.sh $TIER $mid --refine    （首挂点 $failc 后的 ×1.5 细化点）"
        else
          echo "      细化步长已足够小，直接正式: bash xb_run.sh $TIER $okc --formal"
        fi
      fi
    elif [[ "$PHASE" == "refine" ]]; then
      echo "    细化点达标 → 正式 + 稳态:"
      echo "      bash xb_run.sh $TIER $CONC --formal"
      echo "      bash xb_run.sh $TIER $CONC --steady"
    elif [[ "$PHASE" == "formal" ]]; then
      echo "    正式数据已出 → 30 分钟稳态: bash xb_run.sh $TIER $CONC --steady"
    fi
  else
    if [[ "$PHASE" == "probe" || "$PHASE" == "refine" ]]; then
      if (( okc > 0 )); then
        echo "    不达标 → 候选最大稳定并发 = $okc，走正式: bash xb_run.sh $TIER $okc --formal"
      else
        echo "    连最低点都不达标 → 该档记 /（可降序补探 4/2/1 后再定）"
      fi
    fi
  fi
}

# ======================= 主流程 =======================
echo "=================================================================="
echo " 推理服务 · 压测编排（$PHASE）  档位=$TIER 并发=$CONC"
echo " 服务: $BASE_URL$ENDPOINT  backend=$BACKEND  served-model-name=${SERVED_MODEL_NAME:-（跟随 --model）}"
echo " 模型tokenizer: $MODEL"
echo " 输入/前缀/后缀/输出: $TIER_TOTAL / $TIER_PREFIX / $TIER_SUFFIX / $TIER_OUT"
echo " 锚定: TTFT P90 <= ${TIER_ANCHOR}ms   TPOT P90 <= ${TPOT_ANCHOR_MS}ms   成功率 >= ${SUCCESS_RATE_MIN}%"
if (( RESET_ENABLE == 1 )); then
  echo " 清缓存: 开（硬门禁）候选端点: $(reset_candidates | tr '\n' ' ')"
else
  echo " 清缓存: 关（RESET_ENABLE=0，仅调试用）"
fi
echo " 记录: $POINTS"
echo "=================================================================="
if (( DRY == 0 )); then check_service; fi

# dry-run 零副作用：不建文件、不写行
if (( DRY == 0 )); then init_points; fi
MEETS=""
ABORT=0

if [[ "$PHASE" == "steady" ]]; then
  # 稳态目标 = "连续跑满 STEADY_MIN 分钟"。
  # 第一块标定；之后按实测 RPS 自动放大到"单块覆盖剩余时长"，
  # 使最终那块本身就是一段连续 ≥STEADY_MIN 分钟的稳定运行（而非多块拼凑）。
  # ⚠️ 统计只算【本次运行】新增的行（points.tsv 跨 run 累积，历史失败会污染结论）
  start_line="$( [[ -s "$POINTS" ]] && wc -l < "$POINTS" || echo 0 )"
  start_all="$(date +%s)"
  chunk=0
  while :; do
    elapsed=$(( $(date +%s) - start_all ))
    (( elapsed >= STEADY_MIN * 60 )) && break
    if (( STEADY_MAX_CHUNKS > 0 && chunk >= STEADY_MAX_CHUNKS )); then
      echo "达到 STEADY_MAX_CHUNKS=$STEADY_MAX_CHUNKS，停止"; break
    fi
    chunk=$(( chunk + 1 ))
    if (( STEADY_AUTOSIZE == 1 )); then
      remaining=$(( STEADY_MIN * 60 - elapsed ))
      info="$(last_rps "$TIER" "$CONC" steady)"
      if [[ -n "$info" ]]; then
        IFS='|' read -r rps rcnt rts rscope <<< "$info"
        N="$(awk -v r="$rps" -v s="$remaining" 'BEGIN{n=int(r*s*1.1); if(n<1)n=1; printf "%d", n}')"
        echo "  [autosize] 引用最近 $rcnt 次实测 RPS 均值=$rps（$rscope，最后一条 $rts）× 剩余 ${remaining}s × 1.1 → num_prompts=$N"
      else
        echo "  [autosize] 暂无同档同并发实测 RPS，本块用默认 num_prompts=$N 标定"
      fi
    fi
    echo ""
    echo "== 稳态第 $chunk 块（已累计 $(( elapsed / 60 )) 分 $(( elapsed % 60 )) 秒 / 目标 ${STEADY_MIN} 分钟）=="
    if ! run_once "$chunk"; then echo "  ⛔ 稳态中止（清缓存失败）"; ABORT=1; break; fi
    append_point "$chunk"
    (( SLEEP_BETWEEN > 0 )) && [[ "$DRY" != "1" ]] && sleep "$SLEEP_BETWEEN"
  done
  total=$(( $(date +%s) - start_all ))
  # 只看 NR>start_line 的行（= 本次稳态跑出来的块）
  nbad="$(awk -F'\t' -v t="$TIER" -v c="$CONC" -v s="$start_line" 'NR>s && $2==t && $3==c && $4=="steady" && $21=="不达标" {n++} END{print n+0}' "$POINTS")"
  nnd="$(awk -F'\t' -v t="$TIER" -v c="$CONC" -v s="$start_line" 'NR>s && $2==t && $3==c && $4=="steady" && $21=="无法判定" {n++} END{print n+0}' "$POINTS")"
  ntot="$(awk -F'\t' -v t="$TIER" -v c="$CONC" -v s="$start_line" 'NR>s && $2==t && $3==c && $4=="steady" {n++} END{print n+0}' "$POINTS")"
  maxblk="$(awk -F'\t' -v t="$TIER" -v c="$CONC" -v s="$start_line" 'NR>s && $2==t && $3==c && $4=="steady" && $20+0>0 {if($20+0>m)m=$20+0} END{print m+0}' "$POINTS")"
  echo ""
  echo "------------------------------------------------------------------"
  echo " [本次稳态] 共 $ntot 块，累计 $(( total / 60 )) 分 $(( total % 60 )) 秒，单块最长 $(( maxblk / 60 )) 分 $(( maxblk % 60 )) 秒"
  if (( ABORT == 1 )); then
    echo " [稳态结论] 中止：清缓存门禁未通过，无有效数据"
  elif (( maxblk >= STEADY_MIN * 60 && nbad == 0 && nnd == 0 )); then
    echo " [稳态结论] 通过：单块连续 $(( maxblk / 60 )) 分钟（≥ ${STEADY_MIN} 分钟）全程达标"
  elif (( total >= STEADY_MIN * 60 && nbad == 0 && nnd == 0 )); then
    echo " [稳态结论] 通过（分块拼接：$ntot 块 / 累计 $(( total / 60 )) 分钟 / 单块最长 $(( maxblk / 60 )) 分钟）"
    echo "            ⚠️ 方案 §6.1.3 第4条要求「连续」，建议 --target-min ${STEADY_MIN} 单块跑满后复跑确认"
  elif (( nnd > 0 )); then
    echo " [稳态结论] 无法判定：$nnd / $ntot 块缺结果字段，请核对 vllm 输出字段"
  elif (( nbad > 0 )); then
    echo " [稳态结论] 不通过：$nbad / $ntot 块不达标（未满足「连续 ≥ ${STEADY_MIN} 分钟」）→ 最大稳定并发需降档"
  else
    echo " [稳态结论] 未跑满：累计 $(( total / 60 )) 分钟 < ${STEADY_MIN} 分钟"
  fi
  echo " 逐块明细: $POINTS   （OOM / 服务崩溃另需人工核对服务端日志）"
  echo "------------------------------------------------------------------"
elif [[ "$PHASE" == "warmup" ]]; then
  # 预热也做 autosize：默认 WARMUP_MULT=10 的标定块 → 按实测 RPS 放大到单块跑满 WARMUP_MIN
  start_all="$(date +%s)"
  chunk=0
  while :; do
    elapsed=$(( $(date +%s) - start_all ))
    (( elapsed >= WARMUP_MIN * 60 )) && break
    if (( WARMUP_MAX_CHUNKS > 0 && chunk >= WARMUP_MAX_CHUNKS )); then
      echo "达到 WARMUP_MAX_CHUNKS=$WARMUP_MAX_CHUNKS，停止"; break
    fi
    chunk=$(( chunk + 1 ))
    if (( WARMUP_AUTOSIZE == 1 && chunk > 1 )); then
      remaining=$(( WARMUP_MIN * 60 - elapsed ))
      info="$(last_rps "$TIER" "$CONC" warmup)"
      if [[ -n "$info" ]]; then
        IFS='|' read -r rps rcnt rts rscope <<< "$info"
        N="$(awk -v r="$rps" -v s="$remaining" 'BEGIN{n=int(r*s*1.1); if(n<1)n=1; printf "%d", n}')"
        echo "  [autosize] 引用 RPS=$rps（$rscope，$rts）× 剩余 ${remaining}s × 1.1 → num_prompts=$N"
      fi
    fi
    echo ""
    echo "== 预热第 $chunk 块（累计 $(( elapsed / 60 )) 分 / 目标 ${WARMUP_MIN} 分钟，num_prompts=$N）=="
    if ! run_once "$chunk"; then echo "  ⛔ 预热中止（清缓存失败）"; ABORT=1; break; fi
    append_point "$chunk"
  done
  echo ""
  echo " [预热结束] 共 $chunk 块 / 累计 $(( ($(date +%s) - start_all) / 60 )) 分钟，可开始探测"
else
  for (( rep = 1; rep <= DEF_REPEAT; rep++ )); do
    if ! run_once "$rep"; then ABORT=1; break; fi
    append_point "$rep"
    (( SLEEP_BETWEEN > 0 )) && [[ "$DRY" != "1" ]] && sleep "$SLEEP_BETWEEN"
  done
  if (( DRY == 0 )); then suggest_next; fi
fi

echo ""
echo "=================================================================="
echo " 记录已更新: $POINTS"
echo " 出汇总表:   bash $(basename "${BASH_SOURCE[0]}") --report"
echo " 提醒: 30 分钟稳态用 --steady；OOM / 服务崩溃需人工核对服务端日志"
echo "=================================================================="
if (( ABORT == 1 )); then
  echo " ⛔ 本次有调用被中止（清缓存门禁未通过），未产生有效数据" >&2
  exit 1
fi
exit 0
