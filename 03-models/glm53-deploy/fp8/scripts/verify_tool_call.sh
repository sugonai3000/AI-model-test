#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

control=$(control_row)
host=$(awk '{print $1}' <<<"$control")
ip=$(awk '{print $5}' <<<"$control")
out="$ROOT/validation/toolcall-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$out"
base="http://$ip:$ROUTER_PORT"

request() {
    local name=$1 payload=$2 code
    code=$(curl --noproxy '*' -sS -m 180 -o "$out/$name.body" -w '%{http_code} %{time_total}' \
        -H 'Content-Type: application/json' -d "$payload" "$base/v1/chat/completions")
    printf '%s %s\n' "$name" "$code" | tee -a "$out/result.txt"
    [[ "$code" == 200* ]]
}

curl --noproxy '*' -fsS -m 15 "$base/v1/models" >"$out/models.json"
request normal "{\"model\":\"$SERVED_MODEL_NAME\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly NORMAL_OK\"}],\"max_tokens\":128,\"temperature\":0,\"stream\":false}"
request tool1 "{\"model\":\"$SERVED_MODEL_NAME\",\"messages\":[{\"role\":\"user\",\"content\":\"Call fn1 now.\"}],\"max_tokens\":512,\"temperature\":0,\"stream\":false,\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"fn1\",\"description\":\"function 1\",\"parameters\":{\"type\":\"object\",\"properties\":{\"p1\":{\"type\":\"string\"}},\"required\":[\"p1\"]}}}],\"tool_choice\":{\"type\":\"function\",\"function\":{\"name\":\"fn1\"}}}"
request tool2 "{\"model\":\"$SERVED_MODEL_NAME\",\"messages\":[{\"role\":\"user\",\"content\":\"Call lookup_weather for Beijing.\"}],\"max_tokens\":512,\"temperature\":0,\"stream\":false,\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"lookup_weather\",\"description\":\"weather\",\"parameters\":{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}}}],\"tool_choice\":\"required\"}"
request after_tools "{\"model\":\"$SERVED_MODEL_NAME\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly AFTER_TOOLS_OK\"}],\"max_tokens\":128,\"temperature\":0,\"stream\":false}"
printf 'PASS %s\n' "$out" | tee -a "$out/result.txt"
