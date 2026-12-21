#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# agentic 资产解包：把 95 MB 的语料包铺成可直接当 HF_HOME 用的目录
#
# 语料包内是 hub/ 快照（含相对软链）+ datasets/ 预处理缓存，必须整包解，
# 不能用 cp -L（会把软链展平成 568 MB 的实体文件，布局就废了）。
#
# 用法：
#   bash agentic_assets.sh --info                      # 只报告本机有哪些资产
#   bash agentic_assets.sh --untar /data/hf            # 解包到 /data/hf/agentic-hf-cache
#   bash agentic_assets.sh --untar /data/hf --bake     # 解包后顺手用指定 venv 重新 bake
#
# 默认从 $ACB_AGENTIC_ASSETS（或本 skill 的 ../assets、/d/sugon/_assets/acb-agentic）
# 找 agentic-hf-cache-256k.tar.gz 与 SHA256SUMS。
#
# 退出码：0 成功；3 缺资产或校验失败
# ══════════════════════════════════════════════════════════════════════════
set -uo pipefail

ASSET_DIRS=(
  "${ACB_AGENTIC_ASSETS:-}"
  "$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)/assets"
  "/d/sugon/_assets/acb-agentic"
  "$HOME/acb-agentic-bundle"
)
TAR_NAME="agentic-hf-cache-256k.tar.gz"
TOP_DIR="agentic-hf-cache"

DEST=""
DO_BAKE=0
PY=""
REPO="semianalysisai/cc-traces-weka-062126-256k"
ROWS=393

while [ $# -gt 0 ]; do
  case "$1" in
    --untar)  DEST="$2"; shift ;;
    --bake)   DO_BAKE=1 ;;
    --python) PY="$2"; shift ;;
    --repo)   REPO="$2"; shift ;;
    --rows)   ROWS="$2"; shift ;;
    --info)   : ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

find_asset() {
  local n="$1"
  for d in "${ASSET_DIRS[@]}"; do
    [ -n "$d" ] && [ -f "$d/$n" ] && { echo "$d/$n"; return 0; }
  done
  return 1
}

TAR="$(find_asset "$TAR_NAME")" || TAR=""
SUMS="$(find_asset "SHA256SUMS")" || SUMS=""
MANIFEST="$(find_asset "corpus-manifest.txt")" || MANIFEST=""

# 离线 wheel 包位置（与语料同基地的子目录，或 ACB_AGENTIC_WHEELS 指定）
WHEELS_DIR="${ACB_AGENTIC_WHEELS:-}"
if [ -z "$WHEELS_DIR" ]; then
  for d in "${ASSET_DIRS[@]}"; do
    if [ -n "$d" ] && [ "$(find "$d/wheels-py312-linux" -maxdepth 1 -name '*.whl' 2>/dev/null | wc -l)" -ge 100 ]; then
      WHEELS_DIR="$d/wheels-py312-linux"; break
    fi
  done
fi

echo "=== 资产定位 ==="
if [ -z "$TAR" ]; then
  echo "  [FAIL] 找不到 $TAR_NAME"
  echo "         把下载的包放到以下任一位置，或用 ACB_AGENTIC_ASSETS 指定："
  for d in "${ASSET_DIRS[@]}"; do [ -n "$d" ] && echo "           $d"; done
  exit 3
fi
echo "  [OK]   语料包 $TAR  ($(du -h "$TAR" | cut -f1))"
[ -n "$SUMS" ] && echo "  [OK]   校验文件 $SUMS" || echo "  [WARN] 无 SHA256SUMS，跳过校验"
[ -n "$MANIFEST" ] && echo "  [OK]   清单 $MANIFEST" || echo "  [WARN] 无 corpus-manifest.txt"
if [ -n "$WHEELS_DIR" ]; then
  NW=$(find "$WHEELS_DIR" -maxdepth 1 -name '*.whl' 2>/dev/null | wc -l)
  echo "  [OK]   离线 wheel $WHEELS_DIR  ($NW 个，$(du -sh "$WHEELS_DIR" | cut -f1))"
else
  echo "  [WARN] 找不到离线 wheel（应有 139 个 / 225MB，默认在语料包旁 wheels-py312-linux/）"
fi

if [ -z "$DEST" ]; then
  echo
  echo "（只做定位。要解包请加 --untar <目标父目录>）"
  if [ -n "$MANIFEST" ]; then
    echo
    echo "=== 清单末尾（语料规模）==="
    tail -3 "$MANIFEST"
  fi
  exit 0
fi

# ── 校验 ─────────────────────────────────────────────────────────────────
if [ -n "$SUMS" ]; then
  echo
  echo "=== sha256 校验 ==="
  WANT="$(grep -F " $TAR_NAME" "$SUMS" | awk '{print $1}' | head -1)"
  GOT="$(sha256sum "$TAR" | awk '{print $1}')"
  if [ -n "$WANT" ] && [ "$WANT" != "$GOT" ]; then
    echo "  [FAIL] 校验和不符"
    echo "         期望 $WANT"
    echo "         实际 $GOT"
    exit 3
  fi
  echo "  [OK]   $GOT"
fi

# ── 平台闸：Windows 建不了软链 ────────────────────────────────────────────
# 语料包的 hub/snapshots 里是 ../../blobs/xxx 相对软链。Windows（Git Bash /
# MSYS）在没有开发者模式或管理员权限时 tar 直接报
#   Cannot create symlink to '../../blobs/xxx': Operation not permitted
# 解出来的快照就是残的，datasets 读不到 traces.jsonl。
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*)
    echo
    echo "  [FAIL] 当前是 Windows shell（$(uname -s)），无法解包 —— 包里是软链结构"
    echo "         语料只在 Linux 目标机上用，别在 Windows 解："
    echo "           1) 把 $TAR 传到目标机"
    echo "           2) 在目标机上跑 bash agentic_assets.sh --untar /data/hf --bake"
    echo "         要本地预览布局，用 WSL 或直接 tar -tzf 看清单。"
    exit 3
    ;;
esac

# ── 解包 ─────────────────────────────────────────────────────────────────
mkdir -p "$DEST" || { echo "[FAIL] 无法创建 $DEST"; exit 3; }
if [ -d "$DEST/$TOP_DIR" ]; then
  echo
  echo "  [WARN] $DEST/$TOP_DIR 已存在，解包会覆盖同名文件（不删多余文件）"
fi

echo
echo "=== 解包到 $DEST ==="
tar -xzf "$TAR" -C "$DEST" || { echo "  [FAIL] 解包失败"; exit 3; }
HF_HOME_DIR="$DEST/$TOP_DIR"

# 软链完整性：快照里是 ../../blobs/xxx 相对链，断一条就读不到 traces.jsonl
SNAP="$HF_HOME_DIR/hub/datasets--${REPO%%/*}--${REPO##*/}/snapshots"
BROKEN=0
if [ -d "$SNAP" ]; then
  BROKEN=$(find "$SNAP" -xtype l 2>/dev/null | wc -l)
fi
if [ "$BROKEN" -gt 0 ]; then
  echo "  [FAIL] 有 $BROKEN 条软链断裂 —— 解包时用了 -L 或有文件缺失，重解"
  exit 3
fi
echo "  [OK]   软链完整"

echo
echo "=== 结果 ==="
echo "  HF_HOME = $HF_HOME_DIR"
du -sh "$HF_HOME_DIR" "$HF_HOME_DIR"/hub "$HF_HOME_DIR"/datasets 2>/dev/null | sed 's/^/    /'
N_ARROW=$(find "$HF_HOME_DIR/datasets" -name '*.arrow' 2>/dev/null | wc -l)
echo "    arrow 分片：$N_ARROW"
if [ -f "$HF_HOME_DIR/datasets/${REPO%%/*}___${REPO##*/}/default/0.0.0/"*/dataset_info.json ]; then
  echo "    dataset_info.json 在位"
fi

# ── 可选 bake ────────────────────────────────────────────────────────────
echo
if [ "$DO_BAKE" -eq 1 ]; then
  echo "=== 重新 bake（用将来跑 aiperf 的那个解释器）==="
  [ -z "$PY" ] && PY="python3"
  BAKE=""
  for c in \
    "$(cd "$(dirname "$0")/../assets/acb-src" 2>/dev/null && pwd)/hf_cache.py" \
    "${ACB_BENCH_SERVING:-}" \
    "$(dirname "$0")/../../../xyzbench-master/aiclusterbench/benchmarks/end_to_end/common/datasets/hf_cache.py" \
    "$HOME/xyzbench-master/aiclusterbench/benchmarks/end_to_end/common/datasets/hf_cache.py" \
    "/public/home/USER/xyzbench-master/aiclusterbench/benchmarks/end_to_end/common/datasets/hf_cache.py"; do
    [ -n "$c" ] && [ -f "$c" ] && { BAKE="$c"; break; }
  done
  if [ -z "$BAKE" ]; then
    echo "  [FAIL] 找不到 hf_cache.py，用 ACB_BENCH_SERVING 指到它"
    exit 3
  fi
  echo "  解释器 $PY"
  echo "  脚本   $BAKE"
  HF_HOME="$HF_HOME_DIR" "$PY" "$BAKE" bake \
      --hf-home "$HF_HOME_DIR" --repo "$REPO" --expect-rows "$ROWS" || exit 3
  HF_HOME="$HF_HOME_DIR" "$PY" "$BAKE" verify \
      --hf-home "$HF_HOME_DIR" --repo "$REPO" --expect-rows "$ROWS" || exit 3
  echo "  [OK]   bake + verify 通过（$ROWS 行）"
else
  echo "下一步（缓存是别的机器/别的 datasets 版本生的，务必重 bake 一次再跑）："
  echo "  bash agentic_assets.sh --untar $DEST --bake --python \$VENV/bin/python"
  echo "  或 bash agentic_setup.sh --hf-home $HF_HOME_DIR --bake ..."
fi
