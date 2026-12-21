#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""最小 TCP 端口转发（用户态，无需 root、无需改系统配置）

用法:
    python3 tcpfwd.py <监听端口> <目标主机> <目标端口> [监听地址]

例:
    python3 tcpfwd.py 18126 1.2.3.4 9922

设计要点:
  - asyncio 单进程双向 relay，64KB 块转发，不缓冲整包 → SSE 流式不被延迟
  - 正确处理半关闭（write_eof），避免客户端提前断开时服务端挂住连接
  - TCP_NODELAY 关闭 Nagle，减少小 chunk 的额外延迟
  - backlog=512，够 512 并发长连接
  - 输出只打连接建立/断开/异常，静默时不产生日志噪声
"""
import asyncio
import os
import socket
import sys
import time

LISTEN_HOST = "1.2.3.4"
PORT = 0
TGT_HOST = ""
TGT_PORT = 0

STAT = {"conn": 0, "total": 0, "up": 0, "down": 0, "fail": 0}


def log(msg):
    print("[%s] %s" % (time.strftime("%F %T"), msg), flush=True)


def _nodelay(writer):
    sock = writer.get_extra_info("socket")
    if sock is None:
        return
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass


async def _relay(reader, writer, key):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            STAT[key] += len(data)
            writer.write(data)
            await writer.drain()
    except (ConnectionResetError, BrokenPipeError, asyncio.IncompleteReadError):
        pass
    except Exception:
        pass
    finally:
        try:
            if writer.can_write_eof():
                writer.write_eof()
        except Exception:
            pass


async def handle(client_r, client_w):
    STAT["conn"] += 1
    STAT["total"] += 1
    peer = client_w.get_extra_info("peername")
    try:
        srv_r, srv_w = await asyncio.wait_for(
            asyncio.open_connection(TGT_HOST, TGT_PORT), timeout=10
        )
    except Exception as e:
        STAT["fail"] += 1
        log("CONNECT-FAIL %s -> %s:%d (%s)" % (peer, TGT_HOST, TGT_PORT, e))
        try:
            client_w.close()
        except Exception:
            pass
        STAT["conn"] -= 1
        return
    _nodelay(client_w)
    _nodelay(srv_w)
    log("OPEN %s  (conn=%d)" % (peer, STAT["conn"]))
    await asyncio.gather(
        _relay(client_r, srv_w, "up"),
        _relay(srv_r, client_w, "down"),
        return_exceptions=True,
    )
    for w in (client_w, srv_w):
        try:
            w.close()
        except Exception:
            pass
    STAT["conn"] -= 1
    log("CLOSE %s  (conn=%d)" % (peer, STAT["conn"]))


async def main():
    srv = await asyncio.start_server(
        handle, LISTEN_HOST, PORT, backlog=512, reuse_address=True
    )
    log(
        "FORWARD 1.2.3.4:%d -> %s:%d  pid=%d" % (PORT, TGT_HOST, TGT_PORT, os.getpid())
    )
    async with srv:
        await srv.serve_forever()


if __name__ == "__main__":
    if len(sys.argv) < 4:
        print(__doc__)
        sys.exit(1)
    PORT = int(sys.argv[1])
    TGT_HOST = sys.argv[2]
    TGT_PORT = int(sys.argv[3])
    if len(sys.argv) >= 5:
        LISTEN_HOST = sys.argv[4]
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        log("STOPPED")
