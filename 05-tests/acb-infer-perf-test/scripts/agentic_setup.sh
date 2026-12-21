#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# agentic 前置条件自检 / 语料烘焙
#
# 只做三件事：查 aiperf 环境、查语料、可选地 bake+verify。不发任何压测请求，
# 不联网（bake/verify 全程 HF_*_OFFLINE=1）。
#
# 用法：
#   bash agentic_setup.sh --check                          # 只诊断
#   bash agentic_setup.sh --check --bake                    # 诊断 + 重建缓存
#   bash agentic_setup.sh --aiperf /data/aiperf-venv/bin/aiperf \
#                         --hf-home /data/hf/agentic-hf-cache \
#                         --tokenizer /data/tokenizer --bake
#   bash agentic_setup.sh --check --wheels <wheels目录>      # 传包前预检离线 wheel
#
# 退出码：0 全通；3 有阻塞项（不能开跑）
# ══════════════════════════════════════════════════════════════════════════
set -uo pipefail

REPO_DEFAULT="semianalysisai/cc-traces-weka-062126-256k"
ROWS_DEFAULT=393

AIPERF=""
HF_HOME_DIR="${HF_HOME:-}"
REPO="$REPO_DEFAULT"
EXPECT_ROWS="$ROWS_DEFAULT"
ACB=""
TOKENIZER=""
WHEELS="${ACB_AGENTIC_WHEELS:-}"
DO_BAKE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --aiperf)     AIPERF="$2"; shift ;;
    --hf-home)    HF_HOME_DIR="$2"; shift ;;
    --repo)       REPO="$2"; shift ;;
    --expect-rows) EXPECT_ROWS="$2"; shift ;;
    --acb)        ACB="$2"; shift ;;
    --tokenizer)  TOKENIZER="$2"; shift ;;
    --wheels)     WHEELS="$2"; shift ;;
    --bake)       DO_BAKE=1 ;;
    --check)      : ;;
    -h|--help)    sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

BLOCKERS=0
WARNS=0
ok()   { echo "  [OK]   $*"; }
warn() { echo "  [WARN] $*"; WARNS=$((WARNS+1)); }
bad()  { echo "  [FAIL] $*"; BLOCKERS=$((BLOCKERS+1)); }
sec()  { echo; echo "── $* ──"; }

# ── 1. aiperf 环境 ────────────────────────────────────────────────────────
sec "aiperf 环境"

if [ -z "$AIPERF" ]; then
  AIPERF="${AIPERF_CLI:-}"
fi
if [ -z "$AIPERF" ]; then
  AIPERF="$(command -v aiperf 2>/dev/null || true)"
fi
if [ -z "$AIPERF" ] && [ -x /opt/aiperf-venv/bin/aiperf ]; then
  AIPERF=/opt/aiperf-venv/bin/aiperf
fi

if [ -z "$AIPERF" ]; then
  bad "找不到 aiperf。建 venv 后把 aiperf_cli 指过来："
  echo "         python3 -m venv /data/aiperf-venv"
  echo "         /data/aiperf-venv/bin/pip install aiperf==0.13.0 datasets==4.8.4"
else
  if [ ! -x "$AIPERF" ]; then
    bad "$AIPERF 不可执行"
  else
    VER="$("$AIPERF" --version 2>&1 | tail -1)"
    RC=$?
    if [ $RC -ne 0 ]; then
      # 最典型：venv 的解释器软链失效
      bad "$AIPERF 执行失败：$VER"
      echo "         多为 venv 的 bin/python3 软链失效（解释器搬家），补软链或重建 venv"
    else
      ok "aiperf $VER  ($AIPERF)"
      VENV_PY="$(dirname "$AIPERF")/python"
      if [ -x "$VENV_PY" ]; then
        if "$VENV_PY" -c "import datasets" 2>/dev/null; then
          ok "datasets $("$VENV_PY" -c 'import datasets;print(datasets.__version__)' 2>/dev/null)"
        else
          bad "$VENV_PY 里没有 datasets —— 语料加载必挂在开跑几分钟后"
          echo "         $VENV_PY -m pip install datasets==4.8.4"
        fi
      else
        warn "同目录没有 python（$(dirname "$AIPERF")/python），无法校验 datasets"
      fi
    fi
  fi
fi

# ── 2. 语料 ───────────────────────────────────────────────────────────────
sec "语料（HF_HOME）"

if [ -z "$HF_HOME_DIR" ]; then
  warn "未指定 hf_home，且 \$HF_HOME 为空 → 会退回 ~/.cache/huggingface，离线机器必挂"
else
  if [ ! -d "$HF_HOME_DIR" ]; then
    bad "hf_home 不存在：$HF_HOME_DIR"
    echo "         现成资产：bash agentic_assets.sh --untar <父目录>（包默认在 D:/sugon/_assets/acb-agentic/）"
  else
    ok "hf_home = $HF_HOME_DIR"
    ORG="${REPO%%/*}"; NAME="${REPO##*/}"
    SAN="${ORG}___${NAME}"
    SNAP_ROOT="$HF_HOME_DIR/hub/datasets--${ORG}--${NAME}"

    if [ -d "$SNAP_ROOT/snapshots" ] && [ -n "$(ls -A "$SNAP_ROOT/snapshots" 2>/dev/null)" ]; then
      ok "原始快照在：$SNAP_ROOT/snapshots"
    else
      bad "缺原始快照：$SNAP_ROOT/snapshots"
      echo "         现成资产：bash agentic_assets.sh --untar <父目录>（包默认在 D:/sugon/_assets/acb-agentic/）"
      echo "         有外网：agentic_corpus.py --variant 256k --dest $HF_HOME_DIR"
      echo "         无外网：从已跑通机器整目录 tar 拷 agentic-hf-cache/（保留软链）"
    fi

    CACHE_DIR="$HF_HOME_DIR/datasets/$SAN"
    N_ENTRIES=0
    if [ -d "$CACHE_DIR" ]; then
      N_ENTRIES=$(find "$CACHE_DIR" -name dataset_info.json 2>/dev/null | wc -l)
    fi
    if [ "$N_ENTRIES" -ge 1 ]; then
      ok "预处理缓存在：$CACHE_DIR（$N_ENTRIES 条）"
    else
      warn "没有 datasets 预处理缓存 —— 离线跑会在开跑几分钟后报 OfflineModeIsEnabled"
      DO_BAKE=1
    fi
  fi
fi

# ── 3. tokenizer ──────────────────────────────────────────────────────────
sec "tokenizer"
if [ -z "$TOKENIZER" ]; then
  warn "未指定 --tokenizer；确认 target.tokenizer_path 在跑压测的环境里可见"
elif [ ! -d "$TOKENIZER" ]; then
  bad "tokenizer 目录不存在：$TOKENIZER（aiperf 会误报 Repo id must be in the form ...）"
else
  FOUND=""
  for f in tokenizer.json tokenizer_config.json vocab.json vocab.txt tokenizer.model spiece.model sentencepiece.bpe.model; do
    [ -f "$TOKENIZER/$f" ] && FOUND="$f" && break
  done
  if [ -n "$FOUND" ]; then
    ok "tokenizer 可用（$FOUND）"
  else
    bad "目录里没有任何 tokenizer 文件：$TOKENIZER"
  fi
fi

# ── 3b. 离线 wheel 包（可选 --wheels，传包前预检）────────────────────────
if [ -n "$WHEELS" ]; then
  sec "离线 wheel 包（$WHEELS）"
  CHECK_PY="${VENV_PY:-}"
  [ -z "$CHECK_PY" ] && CHECK_PY="$(command -v python3 2>/dev/null || echo python3)"

  if [ ! -d "$WHEELS" ]; then
    bad "wheel 目录不存在：$WHEELS（本地落位 D:/sugon/_assets/acb-agentic/wheels-py312-linux/）"
  else
    NW=$(find "$WHEELS" -maxdepth 1 -name '*.whl' 2>/dev/null | wc -l)
    if [ "$NW" -lt 100 ]; then
      bad "wheel 数量异常：只有 $NW 个（应有 139 个）——包没传全"
    else
      ok "wheel 数量 $NW"
    fi
    if [ -f "$WHEELS/SHA256SUMS" ]; then
      if (cd "$WHEELS" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
        ok "sha256 全部通过"
      else
        bad "sha256 校验失败——传输损坏，重新传"
        (cd "$WHEELS" && sha256sum -c SHA256SUMS 2>/dev/null | grep -v ': OK$' | head -5 | sed 's/^/           /')
      fi
    else
      warn "无 SHA256SUMS，跳过完整性校验"
    fi
    PYVER=$("$CHECK_PY" -c 'import sys;print("%d.%d"%(sys.version_info[0],sys.version_info[1]))' 2>/dev/null)
    if [ "$PYVER" = "3.12" ]; then
      ok "解释器 $PYVER（cp312 / cp310-abi3 轮子匹配）"
    elif [ -n "$PYVER" ]; then
      bad "目标解释器是 $PYVER，wheel 是按 3.12 下的——cp312 二进制轮子会拒装"
      echo "         要么换 3.12 解释器，要么按 --python-version 重下整套 wheel"
    fi
    echo "  dry-run 解析（不安装、不联网）..."
    if "$CHECK_PY" -m pip install --dry-run --no-index --find-links "$WHEELS" \
        aiperf==0.13.0 datasets==4.8.4 >/tmp/agentic_wheels_dryrun.log 2>&1; then
      ok "依赖解析闭合，可以离线安装"
    else
      bad "dry-run 解析失败，看 /tmp/agentic_wheels_dryrun.log"
      grep -m 3 -E "ERROR|Cannot|unsupported" /tmp/agentic_wheels_dryrun.log | sed 's/^/           /' | cut -c1-140
    fi
  fi
fi

# ── 4. 定位 hf_cache.py ───────────────────────────────────────────────────
locate_hf_cache() {
  # 优先用 skill 自带副本（assets/acb-src/），脱离 aiclusterbench 也能 bake
  local self
  self="$(cd "$(dirname "$0")/../assets/acb-src" 2>/dev/null && pwd)/hf_cache.py"
  if [ -f "$self" ]; then echo "$self"; return 0; fi
  if [ -n "$ACB" ] && [ -f "$ACB/aiclusterbench/benchmarks/end_to_end/common/datasets/hf_cache.py" ]; then
    echo "$ACB/aiclusterbench/benchmarks/end_to_end/common/datasets/hf_cache.py"
    return 0
  fi
  local pkg
  pkg="$("${VENV_PY:-python3}" -c 'import aiclusterbench,os;print(os.path.dirname(aiclusterbench.__file__))' 2>/dev/null)"
  if [ -n "$pkg" ] && [ -f "$pkg/benchmarks/end_to_end/common/datasets/hf_cache.py" ]; then
    echo "$pkg/benchmarks/end_to_end/common/datasets/hf_cache.py"
    return 0
  fi
  return 1
}

# ── 5. bake + verify ──────────────────────────────────────────────────────
if [ "$DO_BAKE" -eq 1 ]; then
  sec "bake + verify"
  BAKE_PY="${VENV_PY:-}"
  if [ -z "$BAKE_PY" ] || [ ! -x "$BAKE_PY" ]; then
    BAKE_PY="python3"
    warn "没有可用的 venv python，退回 $BAKE_PY —— 缓存格式可能与将来读它的解释器不一致"
  fi
  HF_CACHE="$(locate_hf_cache)" || HF_CACHE=""
  if [ -z "$HF_CACHE" ]; then
    bad "定位不到 hf_cache.py（用 --acb <xyzbench-master 根> 指定，或把 aiclusterbench 装进 PYTHONPATH）"
  elif [ -z "$HF_HOME_DIR" ]; then
    bad "bake 需要 --hf-home"
  else
    echo "  用解释器：$BAKE_PY"
    echo "  脚本    ：$HF_CACHE"
    HF_HOME="$HF_HOME_DIR" "$BAKE_PY" "$HF_CACHE" bake \
        --hf-home "$HF_HOME_DIR" --repo "$REPO" --expect-rows "$EXPECT_ROWS"
    if [ $? -eq 0 ]; then
      HF_HOME="$HF_HOME_DIR" "$BAKE_PY" "$HF_CACHE" verify \
          --hf-home "$HF_HOME_DIR" --repo "$REPO" --expect-rows "$EXPECT_ROWS"
      if [ $? -eq 0 ]; then ok "bake + verify 通过（$EXPECT_ROWS 行）"; else bad "verify 失败"; fi
    else
      bad "bake 失败，看上面报错"
    fi
  fi
fi

# ── 6. 结论 ───────────────────────────────────────────────────────────────
echo
echo "═════════════════════════════════════════════"
if [ "$BLOCKERS" -eq 0 ]; then
  echo "结论：可以开跑（warn $WARNS 项）"
  echo "下一步：bash run_perf.sh --cases agentic_smoke.yaml --tag ag_smoke"
  exit 0
fi
echo "结论：有 $BLOCKERS 项阻塞，先修再跑"
exit 3
