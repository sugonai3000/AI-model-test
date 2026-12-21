#!/bin/bash
pkill -9 -f '[s]glang' 2>/dev/null
sleep 4
pkill -9 -f '[s]glang' 2>/dev/null
sleep 2
n=$(pgrep -f '[s]glang' | wc -l)
p=$(netstat -tln 2>/dev/null | grep -c ':5123')
echo "remain_proc=$n port5123=$p"
