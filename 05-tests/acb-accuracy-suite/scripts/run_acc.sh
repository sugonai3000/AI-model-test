#!/bin/bash
# ══════════════════════════════════════════════════════════════════════════
# ACB 精度测试 · 统一下发入口（GSM8K / MMLU-Pro / DeepSWE）
#
# 用法（在工作区根目录下执行，样例见 references/runbook.md）：
#   bash run_acc.sh --all --tag 20261112          # 三个数据集全跑
#   bash run_acc.sh --case ACC-01 --tag final     # 只跑 GSM8K
#   bash run_acc.sh --case ACC-02 --limit 20 --tag smoke   # MMLU 冒烟 20 条
#   bash run_acc.sh --all --dry-run               # 只打印将执行的命令
#   bash run_acc.sh --all --host p5c4             # 强制用 p5c4 的容器跑
#   bash run_acc.sh --all --host local            # 强制本机（默认 auto：本机没 docker 就用 p5c4）
#
# 产物：
#   configs_acc/<ID>.yaml + manifest.tsv          本次下发的 acb 配置
#   logs/<ID>_<tag>.log                           打屏日志
#   logs/run_index_<tag>.tsv                      轮次索引（含 rc 与耗时）
#   outputs/acc/<ID>/                             结果（取分用 score.py）
#
# 判成败不要只看 rc：ACB 的 benchmark 失败仍可能返回 0，以结果里的 status 为准。
# ══════════════════════════════════════════════════════════════════════════
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CASES=${CASES:-./acc_cases.yaml}
[ -f "$CASES" ] || CASES="$HERE/../assets/acc_cases.yaml"
# shellcheck source=exec_host.sh
. "$HERE/exec_host.sh"

TAG=$(date +%m%d_%H%M)
ONLY=""
LIMIT=""
DRY=0
OUTCFG=configs_acc

while [ $# -gt 0 ]; do
  case "$1" in
    --all)     ONLY="" ;;
    --case)    ONLY="$2"; shift ;;
    --tag)     TAG="$2"; shift ;;
    --limit)   LIMIT="$2"; shift ;;
    --cases)   CASES="$2"; shift ;;
    --out)     OUTCFG="$2"; shift ;;
    --host)    EXEC_HOST="$2"; shift ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
  shift
done

[ -f "$CASES" ] || { echo "找不到用例定义: $CASES"; exit 2; }

PY=${PY:-python3}

# ---- 执行节点：本机 docker 不可用时自动借用 p5c4（详见 exec_host.sh）----
RH=$(resolve_exec_host)
case "$RH" in
  NONE)
    echo "没有可用的 docker 节点：本机无 daemon 权限，${DOCKER_HOSTS:-p5c4} 也连不上。"
    echo "  可选：ssh 免密需可用（ssh ${DOCKER_HOSTS:-p5c4} docker info）；或用 --host local 只跑不依赖容器的用例。"
    [ "$DRY" -eq 1 ] || exit 2
    RH="" ;;
  "") : ;;
  *)  echo "执行节点: ssh $RH（本机无 docker daemon，改用该节点容器；工作目录与数据路径不变）" ;;
esac
export RUN_HOST="$RH"
if [ -z "$RH" ] && ! docker info >/dev/null 2>&1; then
  echo "注意：本次在本机执行，但本机 docker daemon 不可用 —— DeepSWE（ACC-03）会失败，"
  echo "      去掉 --host local 即可自动改用 ${DOCKER_HOSTS:-p5c4}。"
fi

ACB=${ACB:-$(command -v acb)}

# evalscope 类用例要的是"本机能 import acb+evalscope"，跟 docker 无关：
# 本机有就本机跑；本机没有、执行节点上有，才把这类用例也 ssh 过去。
EVAL_HOST=""
if [ -z "${ACB}" ] || [ ! -x "${ACB}" ]; then
  if [ -n "${RUN_HOST}" ] && [ "${RUN_HOST}" != "NONE" ] \
     && ssh -o BatchMode=yes -o ConnectTimeout=5 "$RUN_HOST" 'command -v acb' >/dev/null 2>&1; then
    EVAL_HOST="$RUN_HOST"
    echo "evalscope 用例: 本机无 acb，改在 $RUN_HOST 上跑"
  fi
fi

NOACB=0
if [ -z "${EVAL_HOST}" ] && { [ -z "${ACB}" ] || [ ! -x "${ACB}" ]; }; then
  NOACB=1
  cat <<'EOS'
本机与远端都没有 acb —— evalscope 类用例（GSM8K / MMLU-Pro）会被跳过。
DeepSWE 不受影响（它在 runner 镜像里跑，镜像自带 acb）。
要跑前两个，三条路：
  1) 在带 ACB 的镜像/容器里执行本脚本（推荐，精度依赖都在里面）
  2) export PYTHONPATH=<aiclusterbench 源码目录> 后 pip install -e 该目录
  3) 已装但不在 PATH：export ACB=$(python3 -c "import sysconfig;print(sysconfig.get_path('scripts')+'/acb')")
自检：acb --version 应输出 0.6.x
EOS
fi

export TOKENIZERS_PARALLELISM=false
[ -n "${ACB_SRC:-}" ] && export PYTHONPATH="$ACB_SRC${PYTHONPATH:+:$PYTHONPATH}"

mkdir -p logs "$OUTCFG"

echo "=== [1/3] 生成 acb 配置 ==="
GEN=(--cases "$CASES" --out "$OUTCFG")
[ -n "$ONLY" ] && GEN+=(--case "$ONLY")
[ -n "$LIMIT" ] && GEN+=(--limit "$LIMIT")
"$PY" "$HERE/gen_config.py" "${GEN[@]}" || exit 1
MANIFEST="$OUTCFG/manifest.tsv"
[ -f "$MANIFEST" ] || { echo "缺少 $MANIFEST"; exit 1; }

INDEX="logs/run_index_${TAG}.tsv"
printf 'case\tbackend\tstart\tend\telapsed_s\trc\tlog\toutdir\n' > "$INDEX"

echo
echo "=== [2/3] 下发 ==="
RUN_RC=0
while IFS=$'\t' read -r cid backend outdir title cfg; do
  [ "$cid" = "case" ] && continue
  [ -z "${cid:-}" ] && continue

  if [ "$backend" = "deepswe" ]; then CASE_HOST="$RUN_HOST"; else CASE_HOST="$EVAL_HOST"; fi
  if [ "$NOACB" = 1 ] && [ "$backend" != "deepswe" ]; then
    echo "▶ $cid  $title"
    echo "  跳过：没有可用的 acb（见上方说明）"
    continue
  fi
  log="logs/${cid}_${TAG}.log"
  echo
  echo "──────────────────────────────────────────────────────────────"
  echo "▶ $cid  $title"
  echo "  backend : $backend"
  echo "  config  : $cfg"
  echo "  产物    : $outdir"
  echo "  日志    : $log"
  echo "──────────────────────────────────────────────────────────────"
  mkdir -p "$(dirname "$log")"

  if [ "$backend" = "deepswe" ]; then
    IMG=$(grep -m1 '^\s*image:' "$CASES" | sed 's/.*image:[[:space:]]*//; s/"//g')
    HOST=$(grep -m1 '^\s*model_host:' "$CASES" | sed 's/.*model_host:[[:space:]]*//; s/"//g')
    PORT=$(grep -m1 '^\s*port:' "$CASES" | sed 's/.*port:[[:space:]]*//')
    PROXY=$(grep -m1 '^\s*egress_proxy:' "$CASES" | sed 's/.*egress_proxy:[[:space:]]*//; s/"//g')
    DCFG=$(grep -m1 '^\s*dockercfg:' "$CASES" | sed 's/.*dockercfg:[[:space:]]*//; s/"//g')
    DCFG=${DCFG#./}; DCFG=${DCFG:-dockercfg}
    ABS_CFG=$(cd "$(dirname "$cfg")" && pwd)/$(basename "$cfg")
    CMD=(docker run --rm --name "acc-$cid-$TAG"
      --add-host "local-vllm:${HOST:-1.2.3.4}"
      -e PIER_LOCAL_VLLM_HOST="${HOST:-1.2.3.4}"
      -e PIER_LOCAL_VLLM_PORT="${PORT:-9922}"
      -e no_proxy=1.2.3.4/16,1.2.3.4,localhost,local-vllm
      -e NO_PROXY=1.2.3.4/16,1.2.3.4,localhost,local-vllm
      -e LITELLM_LOCAL_MODEL_COST_MAP=true
      -e DOCKER_BUILDKIT=0
      -e HTTP_PROXY="${PROXY:-http://1.2.3.4:3128}"
      -e HTTPS_PROXY="${PROXY:-http://1.2.3.4:3128}"
      -v "$(pwd)/$DCFG:/root/.docker"
      -v /var/run/docker.sock:/var/run/docker.sock:ro
      -v "$(pwd)":"$(pwd)"
      -w "$(pwd)"
      "${IMG:-deepswe-runner:0.1}"
      -c "acb run --config $ABS_CFG")
  else
    # 默认直接调 acb 可执行文件。若它的 shebang 指向没装 evalscope 的解释器，
    # 用 ACB_VIA_PY=1 强制走 $PY（集群上就是这么绕过的）。
    if [ -n "$CASE_HOST" ]; then
      # 远端由 profile 决定 acb 在哪，不能用本机的绝对路径
      CMD=(acb exec -b inference_acc -c "$cfg" -o "$outdir" --run-id "${cid}_${TAG}")
    elif [ -x "$ACB" ] && [ "${ACB_VIA_PY:-0}" != "1" ]; then
      CMD=("$ACB" exec -b inference_acc -c "$cfg" -o "$outdir" --run-id "${cid}_${TAG}")
    else
      CMD=("$PY" "$ACB" exec -b inference_acc -c "$cfg" -o "$outdir" --run-id "${cid}_${TAG}")
    fi
  fi

  if [ "$DRY" -eq 1 ]; then
    echo "  [dry-run] $(preview_on_host "$CASE_HOST" "${CMD[@]}")"
    continue
  fi

  t0=$(date +%s)
  run_on_host "$CASE_HOST" "${CMD[@]}" 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  t1=$(date +%s)
  echo "◀ $cid 结束 rc=$rc 耗时=$((t1-t0))s"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$cid" "$backend" "$(date -d @"$t0" '+%F %T' 2>/dev/null || echo "$t0")" \
    "$(date -d @"$t1" '+%F %T' 2>/dev/null || echo "$t1")" \
    "$((t1-t0))" "$rc" "$log" "$outdir" >> "$INDEX"
  [ "$rc" -ne 0 ] && RUN_RC=$rc
done < "$MANIFEST"

[ "$DRY" -eq 1 ] && { echo; echo "[dry-run] 未执行。"; exit 0; }

echo
echo "=== [3/3] 取分 ==="
while IFS=$'\t' read -r cid backend outdir title cfg; do
  [ "$cid" = "case" ] && continue
  [ -z "${cid:-}" ] && continue
  echo
  echo "── $cid"
  "$PY" "$HERE/score.py" --run "$outdir" || true
done < "$MANIFEST"

echo
echo "索引: $INDEX"
exit $RUN_RC
