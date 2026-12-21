#!/bin/bash
# ══════════════════════════════════════════════════════════════════════════
# 执行节点解析（被 run_acc.sh / precheck.sh source）
#
# 规则：
#   EXEC_HOST=auto（默认）  本机 docker 可用 → 本机；否则依次探测 DOCKER_HOSTS
#                           里的节点，谁的 docker 能用就用谁（默认 p5c4）
#   EXEC_HOST=local         强制本机
#   EXEC_HOST=p5c4          强制该节点（不探测，连不上就报错）
#
# 为什么需要这个：bastion 这类登录节点上 USER 不在 docker 组，docker.sock 是
# root:docker 660，起不了容器；但同一个 /public/home 在 p5c4 上可见，ssh 过去
# 用它的 daemon 就能跑 DeepSWE，工作目录和题目路径完全不用改。
# ══════════════════════════════════════════════════════════════════════════

resolve_exec_host() {
  local want=${EXEC_HOST:-auto} h
  case "$want" in
    local|LOCAL|-)
      echo ""; return 0 ;;
    auto|AUTO)
      if docker info >/dev/null 2>&1; then echo ""; return 0; fi
      for h in ${DOCKER_HOSTS:-p5c4}; do
        if ssh -o BatchMode=yes -o ConnectTimeout=5 "$h" 'docker info >/dev/null 2>&1' >/dev/null 2>&1; then
          echo "$h"; return 0
        fi
      done
      echo "NONE"; return 0 ;;
    *)
      echo "$want"; return 0 ;;
  esac
}

# 在远端执行一条命令（argv 形式），工作目录保持一致
run_on_host() {  # run_on_host <host|""> <argv...>
  local h="$1"; shift
  if [ -z "$h" ]; then
    "$@"
    return $?
  fi
  local s
  s=$(printf '%q ' "$@")
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" \
      "source /etc/profile >/dev/null 2>&1; cd $(printf '%q' "$PWD") && $s"
}

# 只用于 dry-run 展示
preview_on_host() {  # preview_on_host <host|""> <argv...>
  local h="$1"; shift
  if [ -z "$h" ]; then
    printf '%s ' "$@"; echo
  else
    printf 'ssh %s "cd %s && %s"\n' "$h" "$PWD" "$(printf '%s ' "$@")"
  fi
}
