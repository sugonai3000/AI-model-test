#!/bin/bash
# 在一个新目录里铺好 DeepSWE 一次性全量测试所需的工作区
#
# 用法：bash setup_project.sh <工作根目录> [题目数] [模型端点IP:PORT]
#   bash setup_project.sh /public/home/USER/1105/deepswe 113 1.2.3.4:9922
#
# 做的事：
#   1. 建 src/tasks logs runs configs dockercfg
#   2. 把本 skill 的 scripts/ 拷进去（脚本从 $ROOT/scripts/ 调用）
#   3. 按参数从 assets/config-template.yaml 生成 configs/ds<N>-c2.yaml
#   4. 打印后续必须手动完成的 3 件事
set -u
SKILL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROOT=${1:?usage: setup_project.sh <工作根目录> [题目数] [IP:PORT]}
NTASKS=${2:-113}
ENDPOINT=${3:-1.2.3.4:9922}
IP=${ENDPOINT%%:*}
PORT=${ENDPOINT##*:}

echo "工作区: $ROOT"
mkdir -p "$ROOT"/{src/tasks,configs,logs,runs,dockercfg,scripts}
cp -f "$SKILL_DIR"/scripts/*.sh "$SKILL_DIR"/scripts/*.py "$ROOT/scripts/" 2>/dev/null
chmod +x "$ROOT"/scripts/*.sh "$ROOT"/scripts/*.py 2>/dev/null
echo "  已铺目录并拷入 $(ls "$ROOT/scripts" | wc -l) 个脚本"

CFG="$ROOT/configs/ds${NTASKS}-c2.yaml"
sed -e "s#__ROOT__#$ROOT#g" \
    -e "s#__NTASKS__#$NTASKS#g" \
    -e "s#__TASKS_DIR__#$ROOT/src/tasks#g" \
    -e "s#__API_HOST__#$IP#g" \
    -e "s#__API_PORT__#$PORT#g" \
    "$SKILL_DIR/assets/config-template.yaml" > "$CFG"
echo "  已生成配置: $CFG"

cat <<EOF

=== 还需要手动完成 3 件事 ===

1) 拉题目（113 道 Harbor 格式任务，需 revision 一致才能复现）
   目标: $ROOT/src/tasks/<task-name>/{task.toml,instruction.md,environment/,tests/}
   验证: ls -d $ROOT/src/tasks/*/ | wc -l   → 应为 $NTASKS

2) 准备 docker proxy 配置（否则 pier 建 egress-proxy 时 apt 必失败）
   cp ~/.docker/config.json $ROOT/dockercfg/config.json
   里面需要有 httpProxy/httpsProxy 指向集群出口代理

3) 预拉 runner 镜像与题目基础镜像（可提前一天做，避免占测试窗口）
   docker pull deepswe-runner:0.1
   docker pull aiclusterbench/deepswe-agent-assets:py312-bookworm-mswea2

=== 开跑 ===
cd $ROOT
tmux new -s onepass -d "bash scripts/run_onepass.sh ds${NTASKS}-c2.yaml ds${NTASKS}c2 runs/ds${NTASKS}_c2"
bash scripts/progress.sh ds${NTASKS}c2 runs/ds${NTASKS}_c2

=== 需要覆盖的变量（默认值见各脚本头部）===
  DEEPSWE_ROOT=$ROOT
  DEEPSWE_NTASKS=$NTASKS
  DEEPSWE_API=http://$IP:$PORT
  DEEPSWE_TASKS=$ROOT/src/tasks
  MODEL_HOST=$IP  MODEL_PORT=$PORT
  EGRESS_PROXY=http://1.2.3.4:3128
EOF
