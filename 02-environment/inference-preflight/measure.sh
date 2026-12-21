#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  links) ip -br addr; rdma link show ;;
  disk) test -f "$2"; dd if="$2" of=/dev/null bs=4M count=64 iflag=fullblock ;;
  tcp) iperf3 -c "$2" -p "$3" -t 5 -P 1 -J ;;
  *) echo "Usage: links | disk FILE | tcp HOST PORT" >&2; exit 2 ;;
esac
