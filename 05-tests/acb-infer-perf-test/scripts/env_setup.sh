#!/usr/bin/env bash
# ══════════════════════════════════════════════════════════════════════════
# ACB 测试环境依赖安装（幂等，可重复执行）
#
# 背景：ACB 镜像里 requirements.txt 声明了依赖，但实际镜像漏装了几项。
#      其中 colorlog 是 logger.py 的硬 import，缺了它 acb 的**所有子命令**
#      都会在启动瞬间 Traceback（`acb --help` 能过是因为 argparse 先退出）。
#
# 策略（按顺序，能省则省）：
#   1. 逐个 import 探测，只处理真正缺的
#   2. 先在离线 whl 目录里找（--no-index --find-links），命中就装，不联网
#   3. 离线找不到 / 装失败的，才走 squid 代理 + 国内镜像在线装
#   4. 最后跑一次 `acb list` 验证 CLI 真的可用
#
# 注意：
#   · 必须用 --target 装到 site-packages。镜像里部分 dist-info 属主不对，
#     不带 --target 的普通 install 会报 PermissionError / RECORD 相关错误。
#   · 容器内没有 DNS，直连 pypi 不通，在线装**必须**带代理。
#
# 用法：
#   bash env_setup.sh            # 安装缺失依赖并校验
#   bash env_setup.sh --check    # 只探测，不安装
# ══════════════════════════════════════════════════════════════════════════
set -u

PY=${PY:-python3}
OFFLINE_WHL=${OFFLINE_WHL:-/public/home/USER/1027/whl310}
PROXY=${PROXY:-http://1.2.3.4:3128}
MIRROR=${MIRROR:-https://pypi.tuna.tsinghua.edu.cn/simple}
CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

SP=$($PY -c 'import site; print(site.getsitepackages()[0])' 2>/dev/null)
[ -n "$SP" ] || { echo "!! 无法确定 site-packages"; exit 1; }

# import 名 : pip 包名   —— 两列对齐，避免混淆（yaml≠pyyaml 之类）
PAIRS="
colorlog:colorlog
tabulate:tabulate
plotly:plotly
kaleido:kaleido
platformdirs:platformdirs
ptyprocess:ptyprocess
narwhals:narwhals
aiohttp:aiohttp
tqdm:tqdm
transformers:transformers
tokenizers:tokenizers
huggingface_hub:huggingface_hub
numpy:numpy
yaml:PyYAML
psutil:psutil
omegaconf:omegaconf
jinja2:Jinja2
click:click
rich:rich
requests:requests
jsonschema:jsonschema
pandas:pandas
scipy:scipy
matplotlib:matplotlib
torch:torch
"

echo "=== 1. 依赖探测（site-packages: $SP）==="
MISS_IMPORT=""
MISS_PIP=""
for pair in $PAIRS; do
  imp=${pair%%:*}
  pip=${pair##*:}
  if $PY -c "import $imp" >/dev/null 2>&1; then
    :
  else
    MISS_IMPORT="$MISS_IMPORT $imp"
    MISS_PIP="$MISS_PIP $pip"
  fi
done

if [ -z "$MISS_IMPORT" ]; then
  echo "  全部齐全，无需安装"
else
  echo "  缺失 import:$MISS_IMPORT"
  echo "  对应 pip  :$MISS_PIP"
fi

if [ "$CHECK_ONLY" -eq 1 ] || [ -z "$MISS_IMPORT" ]; then
  echo
  echo "=== acb CLI 自检 ==="
  acb list >/dev/null 2>&1 && echo "  acb list  OK" || echo "  acb list  失败"
  exit 0
fi

# ── 2. 离线优先 ────────────────────────────────────────────────────────────
echo
echo "=== 2. 离线安装（$OFFLINE_WHL）==="
STILL=""
if [ -d "$OFFLINE_WHL" ]; then
  for pip in $MISS_PIP; do
    if ls "$OFFLINE_WHL" 2>/dev/null | grep -qi "^${pip}-"; then
      out=$($PY -m pip install --no-index --find-links="$OFFLINE_WHL" \
             --no-deps --no-cache-dir --target "$SP" "$pip" 2>&1)
      if echo "$out" | grep -q "Successfully installed"; then
        echo "  OK    $pip  (离线)"
      else
        echo "  FAIL  $pip  (离线，转在线)"
        STILL="$STILL $pip"
      fi
    else
      STILL="$STILL $pip"
    fi
  done
else
  echo "  离线目录不存在，全部转在线"
  STILL="$MISS_PIP"
fi

# ── 3. 在线兜底 ────────────────────────────────────────────────────────────
if [ -n "${STILL// /}" ]; then
  echo
  echo "=== 3. 在线安装（代理 + 镜像）==="
  echo "  packages:$STILL"
  export http_proxy="$PROXY" https_proxy="$PROXY"
  $PY -m pip install --no-cache-dir --timeout 60 \
      -i "$MIRROR" --trusted-host "$(echo "$MIRROR" | sed 's#https://##; s#/.*##')" \
      --target "$SP" $STILL 2>&1 | tail -8
  unset http_proxy https_proxy
fi

# ── 4. 校验 ────────────────────────────────────────────────────────────────
echo
echo "=== 4. 复检 ==="
BAD=""
for pair in $PAIRS; do
  imp=${pair%%:*}
  $PY -c "import $imp" >/dev/null 2>&1 || BAD="$BAD $imp"
done
[ -n "$BAD" ] && echo "  仍缺失:$BAD" || echo "  全部就绪"

echo
echo "=== acb CLI 自检 ==="
if acb list >/dev/null 2>&1; then
  echo "  acb list  OK（$(acb list 2>/dev/null | grep -cE '^\| [a-z]') 个 benchmark）"
else
  echo "  acb list  失败，前 15 行输出："
  acb list 2>&1 | tail -15
fi
