#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# 6.2 在线推理性能测试 —— 编排脚本
#
# 干三件事：
#   1. 按 cases.yaml 生成 acb 配置
#   2. 逐用例跑压测，把「打屏日志」逐字节落到 logs/
#   3. 跑完自动汇总成报告
#
# 用法：
#   bash run_perf.sh --dry-run                # 只看要跑什么，不发任何请求
#   bash run_perf.sh                          # 跑全部用例
#   bash run_perf.sh --case TC-6.2-01         # 只跑一个
#   bash run_perf.sh --tag w1 --check         # 带服务健康检查（会发 1 次 /v1/models）
#
# 产物：
#   logs/<case>_<tag>.log           打屏日志（终端上看到的全部内容，原样）
#   logs/<case>_<tag>.clean.log     同上，但把进度条 \r 换成换行，方便 grep
#   logs/run_index_<tag>.tsv        本次运行的清单：用例/日志/退出码/耗时
#   outputs/perf/<case>/details/... 每档结果 JSON + 压测工具原生日志
# ══════════════════════════════════════════════════════════════════════════
set -uo pipefail

cd "$(dirname "$0")" || exit 1

CASES=cases.yaml
GENDIR=configs_gen
TAG=$(date +%m%d_%H%M)
DRY=0
ONLY=""
CHECK=0
PY="${PY:-python3}"
SKIP_GEN=0
ACB=${ACB:-acb}      # 与 run_retest.sh 一致：acb 不在 PATH 时用 ACB=/path/to/acb

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY=1 ;;
    --case)      ONLY="$2"; shift ;;
    --cases)     CASES="$2"; shift ;;
    --tag)       TAG="$2"; shift ;;
    --check)     CHECK=1 ;;
    --no-gen)    SKIP_GEN=1 ;;
    --python)    PY="$2"; shift ;;
    -h|--help)   sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

mkdir -p logs

# ── 1. 生成配置 ───────────────────────────────────────────────────────────
if [ "$SKIP_GEN" -eq 0 ]; then
  echo "=== 生成 acb 配置 ==="
  if [ -n "$ONLY" ]; then
    "$PY" gen_config.py --cases "$CASES" --out "$GENDIR" --case "$ONLY" || exit 1
  else
    "$PY" gen_config.py --cases "$CASES" --out "$GENDIR" || exit 1
  fi
fi

MANIFEST="$GENDIR/manifest.tsv"
[ -f "$MANIFEST" ] || { echo "缺少 $MANIFEST"; exit 1; }

# ── 2. 可选：服务健康探测（--check 才发请求）──────────────────────────────
if [ "$CHECK" -eq 1 ]; then
  API_URL=$("$PY" - "$CASES" <<'EOF'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1], encoding='utf-8'))
print(d['target']['api_url'].rstrip('/'))
EOF
)
  echo "=== 健康探测: $API_URL/models ==="
  code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' --noproxy '*' "$API_URL/models" || echo 000)
  echo "  HTTP $code"
  if [ "$code" != "200" ]; then
    echo "  !! 服务未就绪，已中止（不发压测请求）"
    exit 3
  fi
fi

# ── 3. 逐用例执行 ─────────────────────────────────────────────────────────
INDEX="logs/run_index_${TAG}.tsv"
: > "$INDEX"
printf 'case\tstart\tend\telapsed_s\trc\tlog\toutdir\n' >> "$INDEX"

RUN_RC=0
while IFS=$'\t' read -r cid outdir title cfg; do
  [ -n "$cid" ] || continue

  log="logs/${cid}_${TAG}.log"
  clean="logs/${cid}_${TAG}.clean.log"

  echo
  echo "════════════════════════════════════════════════════════════════"
  echo "▶ $cid  $title"
  echo "  配置 : $cfg"
  echo "  产物 : $outdir"
  echo "  日志 : $log"
  echo "════════════════════════════════════════════════════════════════"

  run_id="${cid}_${TAG}"
  cmd=("$ACB" exec -b inference_perf -c "$cfg" -o "$outdir" --run-id "$run_id")

  if [ "$DRY" -eq 1 ]; then
    echo "  [dry-run] ${cmd[*]} 2>&1 | tee $log"
    continue
  fi

  t0=$(date +%s)
  # 打屏日志：stdout+stderr 全量落盘，同时照常打印到终端
  "${cmd[@]}" 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  t1=$(date +%s)

  # 进度条里的 \r 会让 grep 失效，另存一份清洗版
  tr '\r' '\n' < "$log" > "$clean" 2>/dev/null || true

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$cid" "$(date -d @"$t0" '+%H:%M:%S' 2>/dev/null || echo "$t0")" \
    "$(date -d @"$t1" '+%H:%M:%S' 2>/dev/null || echo "$t1")" \
    "$((t1 - t0))" "$rc" "$log" "$outdir" >> "$INDEX"

  echo "◀ $cid 结束 rc=$rc 耗时=$((t1 - t0))s"
  [ "$rc" -ne 0 ] && RUN_RC=$rc

done < "$MANIFEST"

# ── 4. 汇总 ───────────────────────────────────────────────────────────────
if [ "$DRY" -eq 1 ]; then
  echo
  echo "[dry-run] 未执行任何压测，未生成报告。"
  exit 0
fi

echo
echo "=== 汇总 ==="
"$PY" summarize.py --cases "$CASES" --root "$(dirname "$(head -1 "$MANIFEST" | cut -f2)")" \
  --tag "$TAG" || echo "汇总失败（压测本身可能已跑完，产物仍在 $outdir）"

echo
echo "本次运行清单: $INDEX"
exit "$RUN_RC"
