#!/bin/bash
# pod 内探针：输出 "<sglang进程数> <5123监听数> <4卡VRAM%>"
n=$(pgrep -fc '[s]glang serve')
p=$(netstat -tln 2>/dev/null | grep -c ':5123 ')
v=$(hy-smi 2>/dev/null | grep -E '^[0-9]+[[:space:]]' | head -4 | awk '{printf "%s ", $6}')
echo "$n $p ${v:-n/a}"
