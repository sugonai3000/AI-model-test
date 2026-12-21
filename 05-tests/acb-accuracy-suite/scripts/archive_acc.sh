#!/bin/bash
# ══════════════════════════════════════════════════════════════════════════
# 精度测试归档：把「脚本 + 配置 + 日志 + 结果 + 取分结论」收成可交付目录
#
#   bash archive_acc.sh --dest dist/acc_20261112
#   bash archive_acc.sh --dest dist/acc_x --tag 20261112 --total 113 --tgz
#
# 会按需跳过超大中间产物（evalscope 的 predictions/*.jsonl 动辄 3 GB），
# 只留能复算结论的东西：reports/*.json、results_*.json、category 明细。
# ══════════════════════════════════════════════════════════════════════════
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DEST=""
TAG=""
TOTAL=""
TGZ=0
OUTCFG=${OUTCFG:-configs_acc}

while [ $# -gt 0 ]; do
  case "$1" in
    --dest)  DEST="$2"; shift ;;
    --tag)   TAG="$2"; shift ;;
    --total) TOTAL="$2"; shift ;;
    --out)   OUTCFG="$2"; shift ;;
    --tgz)   TGZ=1 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

[ -n "$DEST" ] || { echo "需要 --dest <目录>"; exit 2; }
MANIFEST="$OUTCFG/manifest.tsv"
[ -f "$MANIFEST" ] || { echo "缺少 $MANIFEST（先跑 run_acc.sh）"; exit 2; }

mkdir -p "$DEST/scripts" "$DEST/cases"
cp "$HERE/run_acc.sh" "$HERE/gen_config.py" "$HERE/score.py" "$HERE/precheck.sh" "$DEST/scripts/" 2>/dev/null
[ -f ./acc_cases.yaml ] && cp ./acc_cases.yaml "$DEST/cases/"
cp "$MANIFEST" "$DEST/cases/" 2>/dev/null

n=0
while IFS=$'\t' read -r cid backend outdir title cfg; do
  [ "$cid" = "case" ] && continue
  [ -z "${cid:-}" ] && continue
  d="$DEST/$cid"
  mkdir -p "$d/config" "$d/logs" "$d/results"
  [ -f "$cfg" ] && cp "$cfg" "$d/config/"

  # 日志：优先按 tag 精确匹配，否则取最新一份
  if [ -n "$TAG" ] && [ -f "logs/${cid}_${TAG}.log" ]; then
    cp "logs/${cid}_${TAG}.log" "$d/logs/"
  else
    latest=$(ls -t logs/${cid}_*.log 2>/dev/null | head -1)
    [ -n "$latest" ] && cp "$latest" "$d/logs/"
  fi

  # 结果：跳过 predictions / *.jsonl，其余整树带走
  if [ -d "$outdir" ]; then
    ( cd "$outdir" && tar cf - \
        --exclude='predictions' --exclude='*.jsonl' --exclude='*.parquet' \
        --exclude='__pycache__' . 2>/dev/null ) | ( cd "$d/results" && tar xf - 2>/dev/null )
  else
    echo "  ! $cid 结果目录不存在: $outdir"
  fi
  echo "  + $cid  $(du -sh "$d" 2>/dev/null | cut -f1)"
  n=$((n+1))
done < "$MANIFEST"

echo
echo "=== 取分 ==="
SCORE_ARGS=(--all --root "$DEST")
[ -n "$TOTAL" ] && SCORE_ARGS+=(--total "$TOTAL")
python3 "$HERE/score.py" "${SCORE_ARGS[@]}" --json "$DEST/score.json" | tee "$DEST/SCORE.txt"

{
  echo "# 精度测试交付包"
  echo
  echo "- 生成时间：$(date '+%F %T')"
  echo "- 用例数：$n"
  echo "- 结论：见 SCORE.txt / score.json"
  echo
  echo "## 目录"
  echo '```'
  echo "scripts/   本次下发所用脚本（run_acc.sh / gen_config.py / score.py / precheck.sh）"
  echo "cases/     acc_cases.yaml（参数单点定义） + manifest.tsv（本次实际下发的配置与产物路径）"
  echo "<ACC-xx>/  config/ 实际 acb 配置   logs/ 打屏日志   results/ 结果（已剔除逐条回答）"
  echo '```'
  echo
  echo "## 复算"
  echo '```bash'
  echo "python3 scripts/score.py --all --root ."
  echo '```'
} > "$DEST/README.md"

if [ "$TGZ" -eq 1 ]; then
  tar czf "${DEST%/}.tar.gz" -C "$(dirname "$DEST")" "$(basename "$DEST")"
  echo "包: ${DEST%/}.tar.gz  $(du -h "${DEST%/}.tar.gz" | cut -f1)"
fi
echo "归档完成: $DEST"
