#!/usr/bin/env bash
set -euo pipefail
count=${1:-6}
[[ "$count" =~ ^[1-9][0-9]*$ ]] || exit 2
for ((i=0;i<count;i++)); do
  date -u +%FT%TZ
  hy-smi
  if ((i+1<count)); then sleep 10; fi
done
