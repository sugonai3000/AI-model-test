#!/bin/bash
# check_image.sh —— 在容器 / Pod 内确认这颗镜像能不能跑 GLM-5.3 PD 分离
#
# 只读，不改任何文件、不启停任何进程。逐项输出 [OK]/[WARN]/[FAIL]/[?]，
# 有 FAIL 时退出码 6，方便脚本化判断。
#
# 用法：
#   bash check_image.sh                    # 在容器内直接跑
#   bash check_image.sh --expect-cards 4   # 顺带校验每节点卡数
#   bash check_image.sh -q                 # 只打非 OK 项（给 precheck 用）
#
# k8s 模式（在 ai01 上执行）：
#   kubectl exec <pod> -- bash /public/home/__ACCOUNT__/1030/check_image.sh
# docker 模式：
#   docker exec glm5 bash -lc 'source /opt/dtk/env.sh && bash /public/home/__ACCOUNT__/1030/check_image.sh'
set -uo pipefail

EXPECT_CARDS=""
QUIET=0
FAILN=0
WARNN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --expect-cards) EXPECT_CARDS="${2:-}"; shift 2 ;;
    -q|--quiet)     QUIET=1; shift ;;
    -h|--help)      awk 'NR>1 && /^set -uo/{exit} NR>1{print}' "$0"; exit 0 ;;
    *) echo "未知参数: $1"; exit 2 ;;
  esac
done

ok()   { [ "$QUIET" = 1 ] || printf "  [OK]   %s\n" "$*"; }
warn() { WARNN=$((WARNN+1)); printf "  [WARN] %s\n" "$*"; }
bad()  { FAILN=$((FAILN+1)); printf "  [FAIL] %s\n" "$*"; }
unk()  { printf "  [?]    %s\n" "$*"; }
sec()  { [ "$QUIET" = 1 ] || { echo; echo "--- $*"; }; }

PY=$(command -v python3 2>/dev/null || command -v python 2>/dev/null || true)

echo "==================== 镜像自检 ===================="
echo "  host : $(hostname 2>/dev/null)"
echo "  time : $(date '+%F %T')"

# ---------- 1. 基础系统 ----------
sec "1. 基础系统"
if [ -r /etc/os-release ]; then
  ok "$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"
else
  unk "无 /etc/os-release"
fi
GLIBC=$(ldd --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+[0-9.]*' | tail -1 || true)
[ -n "$GLIBC" ] && ok "glibc $GLIBC" || unk "读不到 glibc 版本"

# ---------- 2. DTK 运行时 ----------
sec "2. DTK 运行时"
DTK_OK=0
if [ -d /opt/dtk ]; then
  ok "/opt/dtk 存在"
  DTK_OK=1
else
  bad "/opt/dtk 不存在 —— 这不是海光 DCU 运行时镜像"
fi
if [ -r /opt/dtk/env.sh ]; then
  ok "/opt/dtk/env.sh 存在"
else
  [ "$DTK_OK" = 1 ] && warn "/opt/dtk 在但没有 env.sh（版本差异，视情况）" \
                    || bad "/opt/dtk/env.sh 不存在"
fi

# torch 只有在 source 之后才 import 得动，这一步最能说明镜像对不对
[ -r /opt/dtk/env.sh ] && . /opt/dtk/env.sh >/dev/null 2>&1
if [ -n "$PY" ]; then
  TORCH=$("$PY" -c 'import torch;print(torch.__version__)' 2>&1 | tail -1)
  case "$TORCH" in
    *Error*|*error*|*cannot\ open*|*No\ module*)
        bad "import torch 失败：$TORCH" ;;
    *)  ok "torch $TORCH" ;;
  esac
else
  unk "容器内没有 python，跳过 torch 检查"
fi

# ---------- 3. sglang ----------
sec "3. sglang（必须是海光版）"
SGLANG_BIN=$(command -v sglang 2>/dev/null || true)
if [ -n "$SGLANG_BIN" ]; then
  ok "sglang=$SGLANG_BIN"
else
  bad "PATH 里没有 sglang —— p.sh/d.sh 里裸调 'sglang serve' 会直接失败"
fi

# 海光版的判据：安装目录里有 SGLANG_HCU_ 系列开关
if [ -n "$PY" ]; then
  SRCDIR=$("$PY" -c 'import sglang,os;print(os.path.dirname(sglang.__file__))' 2>/dev/null | tail -1)
  if [ -n "$SRCDIR" ] && [ -d "$SRCDIR" ]; then
    N=$(grep -rl "SGLANG_HCU_" "$SRCDIR" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${N:-0}" -gt 0 ]; then
      ok "sglang 源码含 SGLANG_HCU_ 开关（$N 个文件）→ 海光版"
    else
      bad "sglang 源码未发现 SGLANG_HCU_ —— 是上游版，SGLANG_HCU_* 开关会被忽略"
    fi
    ok "sglang 路径 $SRCDIR"
  else
    unk "取不到 sglang 安装路径"
  fi
else
  unk "无 python，无法判断是否海光版（可手工：grep -rl SGLANG_HCU_ <sglang目录>）"
fi

# ---------- 4. 通信库 ----------
sec "4. 通信库（MoE / PD 传输）"
has_lib() {   # $1=关键字  $2=说明
  if ldconfig -p 2>/dev/null | grep -qi "$1"; then ok "$2（ldconfig）"; return 0; fi
  if find /opt /usr/local -maxdepth 4 -iname "*$1*" 2>/dev/null | head -1 | grep -q .; then
    ok "$2（文件）"; return 0
  fi
  bad "$2 未找到"; return 1
}
# rocshmem 常被静态链接进 sglang，容器里 ldconfig / find 都查不到属正常。
# POD5 实测（v1111 镜像）：两项都查不到，但 3P1D 服务正常起来并跑了几小时，
# 所以这里只算 WARN，不当致命项——否则 precheck 会被一条误判挡住整个启动。
set +o pipefail
if ldconfig -p 2>/dev/null | grep -qi rocshmem; then
  ok "rocshmem（ldconfig）"
elif [ -n "$(find /opt /usr/local /usr/lib -maxdepth 5 -iname '*rocshmem*' 2>/dev/null | head -1)" ]; then
  ok "rocshmem（文件）"
else
  warn "rocshmem 未在 ldconfig/文件系统找到 —— 可能静态链接进 sglang（POD5 v1111 实测服务正常）；若启动日志报 rocshmem 错误再查"
fi
set -o pipefail
if [ -n "$PY" ]; then
  if "$PY" -c 'import deep_ep' >/dev/null 2>&1; then ok "deep_ep（python 模块）"
  elif find /opt /usr/local /usr/lib -maxdepth 5 -iname "deep_ep" -type d 2>/dev/null | head -1 | grep -q .; then ok "deep_ep（目录）"
  else warn "没找到 deep_ep —— 若 sglang 内置 DeepEP 可忽略，否则 --moe-a2a-backend deepep 会挂"; fi
  if "$PY" -c 'import mooncake' >/dev/null 2>&1; then ok "mooncake（python 模块）"
  else has_lib mooncake "mooncake" >/dev/null || warn "没找到 mooncake —— PD 之间 KV 传输会挂"; fi
else
  unk "无 python，deep_ep / mooncake 只做了文件级检查"
  has_lib mooncake "mooncake" >/dev/null || warn "没找到 mooncake —— PD 之间 KV 传输会挂"
fi

# ---------- 5. HCU 卡 ----------
sec "5. HCU 卡"
DRIN=0
for d in /dev/dri/renderD*; do [ -e "$d" ] && DRIN=$((DRIN+1)); done
if [ "$DRIN" -gt 0 ]; then
  ok "/dev/dri/renderD* = $DRIN"
  [ -n "$EXPECT_CARDS" ] && { [ "$DRIN" = "$EXPECT_CARDS" ] && ok "与期望卡数 $EXPECT_CARDS 一致" \
                             || bad "卡数 $DRIN ≠ 期望 $EXPECT_CARDS"; }
else
  bad "/dev/dri 下没有 renderD* —— DCU 没直通进容器"
fi
if command -v hy-smi >/dev/null 2>&1; then
  HN=$(hy-smi info 2>/dev/null | grep -cE "^\|?\s*[0-9]+\s" || true)
  ok "hy-smi 可用（解析到 ${HN:-0} 行卡信息，人工核一下）"
else
  warn "hy-smi 不可用 —— 服务能跑但 watch.sh 显存列会退化"
fi

# ---------- 6. RDMA ----------
sec "6. RDMA 设备"
if [ -d /dev/infiniband ]; then
  DEVS=$(ls /dev/infiniband 2>/dev/null | grep -c uverbs || true)
  NAMES=$(ls /dev/infiniband 2>/dev/null | grep uverbs | tr '\n' ' ')
  if [ "${DEVS:-0}" -gt 0 ]; then
    ok "$DEVS 个 uverbs（容器内编号，宿主侧需含 shca_0/1/2/4）"
    [ "$QUIET" = 1 ] || echo "         $NAMES"
  else
    bad "/dev/infiniband 为空 —— 容器没直通 RDMA"
  fi
else
  bad "/dev/infiniband 不存在 —— 容器没直通 RDMA，跨节点必挂"
fi

# ---------- 结论 ----------
echo
echo "==================== 结论 ===================="
if [ "$FAILN" -eq 0 ]; then
  echo "  [PASS] 无致命项（WARN $WARNN 条）"
  [ "$WARNN" -gt 0 ] && echo "         有 WARN，确认与本次部署无关再用"
  exit 0
else
  echo "  [FAIL] $FAILN 项致命问题，镜像/容器不满足要求（WARN $WARNN 条）"
  echo "         对照 references/image-requirements.md 第五节症状表处理"
  exit 6
fi
