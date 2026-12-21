#!/bin/bash
# 在 bastion 上: launch_2node.sh <normal|ll|press> [seeds]
set -u
MODE=${1:?mode}
SEEDS=${2:-100}
WD=/public/home/USER/deepep_perf_20261022
SSH="sudo ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/tmp/kh_launch -o LogLevel=ERROR"
$SSH p4c8 "bash $WD/node_run.sh $MODE 0 $SEEDS" > /tmp/launch_${MODE}_c8.out 2>&1 &
P1=$!
$SSH p4c9 "bash $WD/node_run.sh $MODE 1 $SEEDS" > /tmp/launch_${MODE}_c9.out 2>&1 &
P2=$!
wait $P1; R1=$?
wait $P2; R2=$?
echo "=== launch result: c8=$R1 c9=$R2 ==="
cat /tmp/launch_${MODE}_c8.out /tmp/launch_${MODE}_c9.out