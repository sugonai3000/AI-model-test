#!/bin/bash
# ══════════════════════════════════════════════════════════════════════════
# 精度测试前置自检（只读，不改任何东西）
#
#   bash precheck.sh                 # 用 ./acc_cases.yaml
#   bash precheck.sh --cases x.yaml
#
# 检查四件事：能不能跑（acb/evalscope）、数据在不在（离线 pack）、服务通不通、
# 容器类数据集（DeepSWE）的场地够不够。任一项 FAIL 就不要下发——
# 精度测试动辄十几小时，跑完才发现端点写错是最贵的错误。
# ══════════════════════════════════════════════════════════════════════════
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CASES=${CASES:-./acc_cases.yaml}
[ -f "$CASES" ] || CASES="$HERE/../assets/acc_cases.yaml"
[ "${1:-}" = "--cases" ] && CASES=${2:?}

PY=${PY:-python3}
FAIL=0
say() { printf '%-52s %s\n' "$1" "$2"; }
bad() { FAIL=1; }

# shellcheck source=exec_host.sh
. "$HERE/exec_host.sh"
RH=$(resolve_exec_host)

echo "== 0. 执行节点 =="
case "$RH" in
  NONE)
    say "docker 节点" "本机与 ${DOCKER_HOSTS:-p5c4} 都不可用（换节点 / 加 docker 组 / 修 ssh 免密）"
    bad ;;
  "")
    say "docker 节点" "本机（docker info 通）" ;;
  *)
    say "docker 节点" "ssh $RH（本机无 daemon，自动借用该节点容器）" ;;
esac
DK="docker"; SH=""
if [ -n "$RH" ] && [ "$RH" != "NONE" ]; then
  DK="ssh -o BatchMode=yes -o ConnectTimeout=8 $RH docker"
  SH="ssh -o BatchMode=yes -o ConnectTimeout=8 $RH"
  # 远端只关心两件事：容器 daemon（上面已判断）与 acb 在不在
  RACB=$($SH 'source /etc/profile >/dev/null 2>&1; command -v acb 2>/dev/null' 2>/dev/null | head -1)
  RPY=$($SH 'python3 -V 2>&1 | head -1' 2>/dev/null)
  say "  远端 python" "${RPY:-取不到}"
  if [ -n "$RACB" ]; then
    say "  远端 acb" "$RACB（$(  $SH 'acb --version 2>&1 | head -1' 2>/dev/null)）"
  else
    say "  远端 acb" "无（不影响 DeepSWE：acb 在 runner 镜像里）"
  fi
fi

echo "== 1. evalscope 用例的运行环境（GSM8K / MMLU-Pro）=="
EVAL_OK=0
if command -v acb >/dev/null 2>&1 && $PY -c "import evalscope" 2>/dev/null; then
  say "本机" "acb $(acb --version 2>&1 | head -1) / python $($PY -V 2>&1 | awk '{print $2}')"
  EVAL_OK=1
else
  say "本机" "缺 acb 或 evalscope（当前解释器 $($PY -V 2>&1 | awk '{print $2}')）"
  if [ -n "${RACB:-}" ]; then
    say "改用远端" "$RH 上有 acb，这两个用例会 ssh 过去跑"
    EVAL_OK=1
  fi
fi
if [ "$EVAL_OK" -eq 0 ]; then
  say "结论" "GSM8K/MMLU 无处可跑（acb 只在镜像里时，需在容器内执行）"
  bad
fi
$PY -c "import yaml" 2>/dev/null || { say "本机 import yaml" "缺失（读配置需要）"; bad; }

echo
echo "== 2. 用例与服务（来自 $(basename "$CASES")）=="
SPEC=$($PY - "$CASES" <<'EOP'
import sys, yaml
s = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
t = s.get("target") or {}
r = s.get("run") or {}
print("TARGET\t%s\t%s" % (t.get("api_url", ""), t.get("model", "")))
print("PACKS\t%s" % (r.get("dataset_path", ""),))
for c in s.get("cases") or []:
    print("CASE\t%s\t%s\t%s\t%s" % (c.get("id"), c.get("dataset"), c.get("backend"), c.get("samples", "")))
EOP
)
API=$(echo "$SPEC" | awk -F'\t' '$1=="TARGET"{print $2}')
MODEL=$(echo "$SPEC" | awk -F'\t' '$1=="TARGET"{print $3}')
PACKS=$(echo "$SPEC" | awk -F'\t' '$1=="PACKS"{print $2}')
say "端点" "$API"
say "模型" "$MODEL"
if [ -n "$API" ]; then
  code=$(curl -s -o /tmp/_acc_models.json -w '%{http_code}' --max-time 8 "${API%/}/models" 2>/dev/null)
  say "GET ${API%/}/models" "HTTP $code"
  [ "$code" = "200" ] || bad
  if [ -s /tmp/_acc_models.json ]; then
    got=$(grep -o "\"id\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" /tmp/_acc_models.json | head -3 | sed 's/.*"id"[^"]*"//; s/"$//' | tr '\n' ' ')
    say "served models" "${got:-<解析失败>}"
    echo "$got" | grep -q -- "$MODEL" || { say "模型 id 匹配" "不匹配（配置期望 $MODEL）"; bad; }
  fi
  rm -f /tmp/_acc_models.json
else
  say "端点" "配置里没有 api_url"; bad
fi

echo
echo "== 3. 离线数据集 pack =="
say "pack 根目录" "${PACKS:-<未配置>}"
[ -d "${PACKS:-/nonexistent}" ] || bad
while IFS=$'\t' read -r kind cid ds backend samples; do
  [ "$kind" = "CASE" ] || continue
  pj="$PACKS/$ds/pack.json"
  if [ "$backend" = "deepswe" ]; then
    say "  $cid $ds" "容器数据集，见第 4 项"
    continue
  fi
  if [ -f "$pj" ]; then
    n=$($PY -c "import json;print(json.load(open('$pj')).get('samples','?'))" 2>/dev/null)
    arrow=$(find "$PACKS/$ds/data/datasets" -name '*.arrow' 2>/dev/null | wc -l)
    if [ "$n" = "$samples" ]; then
      say "  $cid $ds" "samples=$n ✓  arrow=$arrow"
    else
      say "  $cid $ds" "samples=$n（配置期望 $samples）"; bad
    fi
    [ "$arrow" -gt 0 ] || { say "  $cid $ds" "没有 .arrow，pack 不完整"; bad; }
  else
    say "  $cid $ds" "缺 $pj"; bad
  fi
done <<< "$SPEC"

echo
echo "== 4. DeepSWE 场地（部署细节见 references/deepswe-deploy.md）=="
DSROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
if echo "$SPEC" | grep -q $'\tdeepswe\t'; then
  RIMG=$(grep -m1 '^[[:space:]]*image:' "$CASES" | sed 's/.*image:[[:space:]]*//; s/"//g'); RIMG=${RIMG:-deepswe-runner:0.1}
  AIMG=$(grep -m1 '^[[:space:]]*offline_agent_asset_image:' "$CASES" | sed 's/.*offline_agent_asset_image:[[:space:]]*//; s/"//g')
  PROXY=$(grep -m1 '^[[:space:]]*egress_proxy:' "$CASES" | sed 's/.*egress_proxy:[[:space:]]*//; s/"//g')

  say "题目目录" "$DSROOT/src/tasks"
  n=$(ls -d "$DSROOT"/src/tasks/*/ 2>/dev/null | wc -l)
  say "题目数" "$n"
  [ "$n" -ge 100 ] || { say "题目数" "少于预期，需先铺场"; bad; }
  [ -d "$DSROOT/dockercfg" ] && say "dockercfg" "存在" || { say "dockercfg" "缺 $DSROOT/dockercfg/config.json"; bad; }

  if $DK info >/dev/null 2>&1; then
    say "docker" "OK $($DK info --format '{{.ServerVersion}}' 2>/dev/null)"
    for im in "$RIMG" "$AIMG"; do
      [ -z "$im" ] && continue
      if $DK image inspect "$im" >/dev/null 2>&1; then say "  镜像 $im" "存在"; else say "  镜像 $im" "缺失（先构建/load）"; bad; fi
    done
    if [ -f "$DSROOT/images.txt" ]; then
      need=$(grep -c . "$DSROOT/images.txt" 2>/dev/null)
      miss=$(grep . "$DSROOT/images.txt" | sort -u \
             | grep -vxF -f <($DK images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null) | wc -l)
      if [ "$miss" -eq 0 ]; then say "  每题基础镜像" "$need/$need 已备"; else say "  每题基础镜像" "缺 $miss/$need（跑 pull_images.sh）"; bad; fi
    else
      say "  images.txt" "缺（无法核对每题基础镜像）"
    fi
    rd=$($DK info --format '{{.DockerRootDir}}' 2>/dev/null)
    [ -n "$rd" ] && say "  docker rootdir 可用" "$($SH df -h "$rd" 2>/dev/null | awk 'NR==2{print $4}')"
    say "  遗留 pier 容器" "$($DK ps -a --format '{{.Names}}' 2>/dev/null | grep -cE '__[a-z0-9]{7}-(main|pier-egress-proxy)-1$')"
    say "  遗留 pier 网络" "$($DK network ls --format '{{.Name}}' 2>/dev/null | grep -cE '__[a-z0-9]{7}')"
  else
    say "docker" "不可用：${RH:-本机} 上的 daemon 起不来"
    bad
  fi

  if [ -n "${PROXY:-}" ]; then
    pcode=$(curl -s -o /dev/null -w '%{http_code}' -x "$PROXY" --max-time 8 https://public.ecr.aws/v2/ 2>/dev/null)
    pcode=${pcode:-000}
    say "出口代理 $PROXY" "HTTP $pcode$([ "$pcode" = "000" ] && echo '（不通）')"
    [ "$pcode" = "000" ] && bad
  fi
else
  say "本次不含 DeepSWE" "跳过"
fi

echo
echo "== 5. 磁盘 =="
for d in /public /data "$PWD"; do
  [ -d "$d" ] && say "$d 可用" "$(df -h "$d" 2>/dev/null | awk 'NR==2{print $4}')"
done

echo
if [ "$FAIL" -ne 0 ]; then
  echo "PRECHECK: FAIL —— 修完再下发。"
  exit 1
fi
echo "PRECHECK: OK"
