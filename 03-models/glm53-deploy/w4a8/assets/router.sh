#!/usr/bin/env bash
set -euo pipefail

unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY

exec python3 -m sglang_router.launch_router \
  --pd-disaggregation \
  --host 0.0.0.0 \
  --port "${PORT:-30000}" \
  --prefill "${P0_URL:?set P0_URL}" "${P0_BOOTSTRAP:?set P0_BOOTSTRAP}" \
  --prefill "${P1_URL:?set P1_URL}" "${P1_BOOTSTRAP:?set P1_BOOTSTRAP}" \
  --prefill "${P2_URL:?set P2_URL}" "${P2_BOOTSTRAP:?set P2_BOOTSTRAP}" \
  --decode "${D0_URL:?set D0_URL}" \
  --prefill-policy round_robin \
  --decode-policy round_robin \
  --pool-max-idle-per-host 256 \
  --pool-idle-timeout-secs 45 \
  --max-concurrent-requests 1024 \
  --tcp-keepalive-secs 60 \
  --worker-startup-timeout-secs 3600 \
  --request-timeout-secs 3600 \
  --queue-timeout-secs 1800 \
  --health-check-timeout-secs 120 \
  --health-check-interval-secs 60 \
  --health-check-endpoint /health \
  --health-failure-threshold 10 \
  --health-success-threshold 1
