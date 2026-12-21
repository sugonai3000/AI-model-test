#!/bin/bash
# ============================================================
# fwdctl.sh —— 用户态 TCP 端口转发管理（无需 root，不改平台配置）
#
# 用途：把 bastion(1.2.3.4) 上的一个端口，转发到集群内可直连地址。
#      典型场景：router 跑在 p5c4 的 docker 容器里（1.2.3.4:9922），
#      外部无法直连，用本脚本在 bastion 上开一个口子对外提供访问。
#
# 用法：
#   bash fwdctl.sh start   [监听端口] [目标IP] [目标端口]
#   bash fwdctl.sh stop    [监听端口]
#   bash fwdctl.sh status  [监听端口]
#   bash fwdctl.sh restart [监听端口] [目标IP] [目标端口]
#
# 默认：18126 -> 1.2.3.4:9922
# 说明：status 的 HTTP 自检固定探测 18126 与上游 1.2.3.4:9922，
#      换端口运行时自检会显示 000，属正常（只看"监听"那一行即可）。
# ============================================================
set -u

PY=/public/home/USER/1030/tcpfwd.py
LOGDIR=/public/home/USER/logs_redirect/fwd
ACTION=${1:-status}
LISTEN_PORT=${2:-18126}
TARGET_HOST=${3:-1.2.3.4}
TARGET_PORT=${4:-9922}
PIDF="$LOGDIR/fwd_${LISTEN_PORT}.pid"
LOG="$LOGDIR/fwd_${LISTEN_PORT}.log"

mkdir -p "$LOGDIR"

ts() { date '+%F %T'; }

find_pid() {
    # 方括号技巧：避免 pgrep 匹配到本脚本自身的命令行
    pgrep -f "tcpfwd[.]py ${LISTEN_PORT} " 2>/dev/null | head -1
}

port_busy() {
    ss -lnt 2>/dev/null | grep -q ":${LISTEN_PORT} "
}

do_start() {
    local pid
    pid=$(find_pid)
    if [ -n "$pid" ]; then
        echo "[$(ts)] 已在运行 pid=$pid  ${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT}"
        return 0
    fi
    if port_busy; then
        echo "[$(ts)] [ERROR] 端口 ${LISTEN_PORT} 已被其它进程占用："
        ss -lntp 2>/dev/null | grep ":${LISTEN_PORT} "
        return 1
    fi
    if [ ! -f "$PY" ]; then
        echo "[$(ts)] [ERROR] 找不到 $PY"
        return 1
    fi
    setsid nohup python3 "$PY" "$LISTEN_PORT" "$TARGET_HOST" "$TARGET_PORT" \
        >> "$LOG" 2>&1 < /dev/null &
    sleep 2
    pid=$(find_pid)
    if [ -z "$pid" ]; then
        echo "[$(ts)] [ERROR] 启动失败，日志尾部："
        tail -8 "$LOG"
        return 1
    fi
    echo "$pid" > "$PIDF"
    echo "[$(ts)] STARTED pid=$pid  ${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT}"
    do_status
}

do_stop() {
    local pid
    pid=$(find_pid)
    if [ -z "$pid" ]; then
        echo "[$(ts)] 未在运行（端口 ${LISTEN_PORT}）"
        rm -f "$PIDF"
        return 0
    fi
    kill "$pid" 2>/dev/null
    local i
    for i in 1 2 3 4 5; do
        sleep 1
        [ -z "$(find_pid)" ] && break
    done
    pid=$(find_pid)
    if [ -n "$pid" ]; then
        echo "[$(ts)] 优雅退出超时，强制 kill -9 pid=$pid"
        kill -9 "$pid" 2>/dev/null
        sleep 1
    fi
    rm -f "$PIDF"
    echo "[$(ts)] STOPPED (端口 ${LISTEN_PORT})"
}

do_status() {
    local pid c1 c2 c3
    pid=$(find_pid)
    echo "---------- 转发状态 ----------"
    if [ -n "$pid" ]; then
        echo "进程    : 运行中 pid=$pid"
        echo "运行时长: $(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')"
    else
        echo "进程    : 未运行"
    fi
    echo "监听    : $(ss -lnt 2>/dev/null | grep ":${LISTEN_PORT} " | awk '{print $4}' | head -1 || echo 无)"
    c1=$(curl --noproxy '*' -s -m 8 -o /dev/null -w '%{http_code}' http://1.2.3.4:18126/v1/models 2>/dev/null)
    c2=$(curl --noproxy '*' -s -m 8 -o /dev/null -w '%{http_code}' http://1.2.3.4:18126/v1/models 2>/dev/null)
    c3=$(curl --noproxy '*' -s -m 8 -o /dev/null -w '%{http_code}' http://1.2.3.4:9922/v1/models 2>/dev/null)
    echo "回环 18126 : ${c1:-000}"
    echo "本机IP 18126: ${c2:-000}"
    echo "上游 9922   : ${c3:-000}"
    echo "日志    : $LOG"
    echo "------------------------------"
}

case "$ACTION" in
    start)   do_start ;;
    stop)    do_stop ;;
    status)  do_status ;;
    restart) do_stop; do_start ;;
    *)
        echo "用法: bash fwdctl.sh {start|stop|status|restart} [监听端口] [目标IP] [目标端口]"
        exit 1
        ;;
esac
