#!/usr/bin/env bash
# 停本机 Step5 服务（在容器内执行，避免命令行里出现匹配串导致自杀）
pids=$(pgrep -f 'vllm serve' || true)
if [[ -z "$pids" ]]; then
  echo "no vllm serve"
  exit 0
fi
echo "killing: $pids"
kill $pids 2>/dev/null || true
for _ in $(seq 1 30); do
  sleep 2
  pgrep -f 'vllm serve' >/dev/null || { echo "stopped"; exit 0; }
done
echo "force kill"
kill -9 $(pgrep -f 'vllm serve') 2>/dev/null || true
