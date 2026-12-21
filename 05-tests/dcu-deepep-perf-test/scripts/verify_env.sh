#!/usr/bin/env bash
# 校验单节点 DeepEP 测试环境（两节点各跑一次，并比对 /opt/dtk 指向是否一致）。
# 用法: WORK_DIR=/public/home/<user>/deepep_perf_YYYYMMDD bash verify_env.sh
# 环境变量: CONTAINER(默认 deepep_<hostname>) WORK_DIR(必填) IFACE(默认 eno2) NPROC(默认 4)
set -uo pipefail

CONTAINER="${CONTAINER:-deepep_$(hostname)}"
WORK_DIR="${WORK_DIR:-}"
IFACE="${IFACE:-eno2}"
NPROC="${NPROC:-4}"
FAIL=0

ok()  { echo "  [OK]   $*"; }
bad() { echo "  [FAIL] $*"; FAIL=1; }

[ -n "$WORK_DIR" ] || { echo "ERROR: 必须指定 WORK_DIR" >&2; exit 2; }

echo "== host=$(hostname) container=$CONTAINER work_dir=$WORK_DIR iface=$IFACE nproc=$NPROC =="

if docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -qx true; then
  ok "容器 $CONTAINER 运行中"
else
  bad "容器 $CONTAINER 不存在或未运行（先跑 deploy_container.sh）"
  exit 1
fi

# 1) 设备节点（low-latency 依赖 /dev/mkfd 与 /dev/infiniband）
for dev in /dev/kfd /dev/mkfd /dev/dri /dev/infiniband; do
  if docker exec "$CONTAINER" test -e "$dev"; then ok "容器内 $dev 存在"; else bad "容器内缺 $dev"; fi
done

# 2) DTK 版本/软链（两节点必须一致）
DTK_REAL="$(docker exec "$CONTAINER" readlink -f /opt/dtk 2>/dev/null || true)"
echo "  [INFO] /opt/dtk -> ${DTK_REAL:-<不存在>}"
if docker exec "$CONTAINER" test -x /opt/dtk/bin/rocm-smi; then ok "/opt/dtk/bin/rocm-smi 存在"; else bad "缺 /opt/dtk/bin/rocm-smi（检查 /opt/dtk 软链）"; fi
echo "  [INFO] 提示: 在两节点分别运行本脚本后，比对上面的 /opt/dtk -> 路径必须相同"

# 3) python / torch / deep_ep / 卡数
PYOUT="$(docker exec "$CONTAINER" python3 -c "
import sys
import torch
info = ['python ' + sys.version.split()[0], 'torch ' + torch.__version__]
try:
    import deep_ep
    v = getattr(getattr(deep_ep, 'version', None), '__version__', None)
    info.append('deep_ep ' + str(v if v else 'import-ok'))
except Exception as e:
    info.append('deep_ep IMPORT-FAIL: ' + repr(e))
try:
    info.append('cards ' + str(torch.cuda.device_count()))
except Exception as e:
    info.append('cards ERROR: ' + repr(e))
print(' | '.join(info))
" 2>&1 | tail -n 1)"
echo "  [INFO] $PYOUT"
if echo "$PYOUT" | grep -q "deep_ep IMPORT-FAIL"; then bad "容器内 deep_ep 无法导入（检查 wheel / PYTHONPATH）"; else ok "deep_ep 可导入"; fi
CARDS="$(echo "$PYOUT" | sed -n 's/.*cards \([0-9]*\).*/\1/p')"
if [ -z "$CARDS" ]; then bad "无法获取可见卡数"; else
  [ "$CARDS" -ge "$NPROC" ] && ok "可见卡数 $CARDS >= NPROC $NPROC" || bad "可见卡数 $CARDS < NPROC $NPROC"
fi

# 4) 宿主机通信网卡（host network，容器内共用）
if command -v ip >/dev/null 2>&1; then
  if ip -o link show 2>/dev/null | grep -q "[[:space:]]${IFACE}[:@]"; then ok "宿主机网卡 $IFACE 存在"; else bad "宿主机未找到网卡 $IFACE（用 ip -o link 确认 IFACE）"; fi
else
  echo "  [WARN] 宿主机无 ip 命令，跳过网卡检查"
fi

# 5) 工作目录与测试脚本可见性
for p in tests/test_intranode.py tests/test_low_latency.py tests_run/test_low_latency.py; do
  if docker exec "$CONTAINER" test -f "$WORK_DIR/$p"; then ok "容器内 $WORK_DIR/$p 存在"; else bad "容器内缺 $WORK_DIR/$p"; fi
done
if docker exec "$CONTAINER" test -d "$WORK_DIR/logs"; then ok "$WORK_DIR/logs 存在"; else
  docker exec "$CONTAINER" mkdir -p "$WORK_DIR/logs" && ok "已创建 $WORK_DIR/logs"
fi

echo "== 结果: $([ "$FAIL" -eq 0 ] && echo PASS || echo FAIL) (host=$(hostname)) =="
exit "$FAIL"
