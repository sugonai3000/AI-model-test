#!/bin/bash
# 串题哨兵 v4 —— 逐容器校验「当前 HEAD 是否仍以本题 base_commit 为祖先」
#
# 为什么需要它：DeepSWE 的 113 道题共用宿主机 docker daemon。一旦有残留网络/镜像/
# 容器，pier 的 compose 项目名就会撞，导致某个容器的 /app 里装着别的题的仓库。
# 这种情况下 agent 干得再对也是零分，且分数看起来「像模型不行」。哨兵负责把这种
# 情况当场抓出来并 kill，避免污染整轮结果。
#
# 变更史（三条都是踩坑换来的，别退回去）：
#   v2  改用「祖先关系」判定，取代「HEAD == base_commit」
#       —— agent 会自己 commit，HEAD 必然不等于 base，用相等会全天误杀
#   v3  容器名改前缀匹配
#       —— pier 把容器名截断到 32 字符，长题目名会被 SKIP，导致漏检
#   v4  修误杀：docker exec 返回空（容器正在退出 / 超时）以前被当成串题直接 kill
#       —— 现在 空结果 -> 重试一次 -> 仍空记 GONE 不判定；
#          命中 BAD -> 5 秒后复判，两次一致才 kill，避免瞬时抖动误杀
#
# 用法：bash sentinel.sh <tag> [kill=0|1]
#   tag 用于日志名 logs/sentinel-<tag>.log
set -u
TAG=${1:-run}
KILL=${2:-0}
ROOT=${DEEPSWE_ROOT:-/public/home/USER/1030/deepswe}
TASKS=${DEEPSWE_TASKS:-$ROOT/src/tasks}
MAP=$ROOT/logs/base_commit.map
LOG=$ROOT/logs/sentinel-$TAG.log
mkdir -p "$ROOT/logs"

# base_commit 索引：题目名 -> base_commit_hash。首次运行生成，之后复用。
if [ ! -s "$MAP" ]; then
  : > "$MAP"
  for d in "$TASKS"/*/; do
    n=$(basename "$d")
    c=$(grep -oE 'base_commit_hash *= *"[0-9a-f]+"' "$d/task.toml" 2>/dev/null | grep -oE '[0-9a-f]{7,40}')
    [ -n "$c" ] && echo "$n $c" >> "$MAP"
  done
fi

# 精确匹配优先；否则前缀唯一则采用；前缀有歧义返回空（记 AMBIG，不判定）
lookup() {
  awk -v t="$1" '
    { if ($1==t) { exact=$2; ex=1 }
      else if (index($1,t)==1) { pref[$1]=$2; np++ } }
    END { if (ex) { print exact; exit }
          if (np==1) { for (k in pref) print pref[k]; exit } }' "$MAP"
}
fullname() {
  awk -v t="$1" '{ if ($1==t) { print $1; exit }
                    else if (index($1,t)==1) { print $1; exit } }' "$MAP"
}

# 探测一个容器：输出 "OK <head>" / "BAD_OBJECT <head>" / "BAD_ANCESTRY <head>" / "NOAPP" / 空（探测失败）
probe() {
  timeout 25 docker exec "$1" bash -c '
    cd /app 2>/dev/null || { echo "NOAPP"; exit 0; }
    base="$1"
    if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then echo "BAD_OBJECT $(git rev-parse HEAD 2>/dev/null)"; exit 0; fi
    if git merge-base --is-ancestor "$base" HEAD 2>/dev/null; then echo "OK $(git rev-parse HEAD)"; exit 0; fi
    echo "BAD_ANCESTRY $(git rev-parse HEAD)"
  ' _ "$2" 2>/dev/null
}

declare -A SEEN
echo "[$(date '+%F %T')] sentinel v4 start tag=$TAG tasks=$(wc -l < "$MAP") kill=$KILL" >> "$LOG"

for i in $(seq 1 20000); do
  for c in $(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '__[a-z0-9]{7}(__verifier__[a-z0-9]+)?-main-1$'); do
    task=$(echo "$c" | sed -E 's/__[a-z0-9]{7}(__verifier__[a-z0-9]+)?-main-1$//')
    exp=$(lookup "$task")
    full=$(fullname "$task")
    if [ -z "$exp" ]; then
      k="$c|ambig"; [ -n "${SEEN[$k]:-}" ] || { echo "[$(date '+%F %T')] AMBIG  $c (无匹配或前缀有歧义)" >> "$LOG"; SEEN[$k]=1; }
      continue
    fi
    if [ "$full" != "$task" ]; then tag="$full(截断名)"; else tag="$full"; fi

    res=$(probe "$c" "$exp")
    if [ -z "$res" ]; then
      sleep 4; res=$(probe "$c" "$exp")
      if [ -z "$res" ]; then
        k="$c|gone"
        [ -n "${SEEN[$k]:-}" ] || { echo "[$(date '+%F %T')] GONE   $c [$tag] 容器已退出或 exec 超时（不计为串题）" >> "$LOG"; SEEN[$k]=1; }
        continue
      fi
    fi
    st=${res%% *}; head=${res#* }

    case "$st" in
      OK)
        if [ "$head" = "$res" ]; then head=""; fi
        k="$c|OK|$head"; [ -n "${SEEN[$k]:-}" ] && continue; SEEN[$k]=1
        echo "[$(date '+%F %T')] OK     $c [$tag] head=$head" >> "$LOG" ;;
      NOAPP)
        sleep 5; res2=$(probe "$c" "$exp"); st2=${res2%% *}
        k="$c|NOAPP|$st2"; [ -n "${SEEN[$k]:-}" ] && continue; SEEN[$k]=1
        if [ "$st2" = "NOAPP" ] || { [ -z "$res2" ] && [ "$KILL" = "1" ]; }; then
          echo "[$(date '+%F %T')] BAD    $c [$tag] 连续两次无 /app  <== 环境异常" >> "$LOG"
          [ "$KILL" = "1" ] && { echo "[$(date '+%F %T')] KILL   $c" >> "$LOG"; docker kill "$c" >/dev/null 2>&1; }
        else
          echo "[$(date '+%F %T')] FLAKY  $c [$tag] 首次 NOAPP，复判=$st2，不处理" >> "$LOG"
        fi ;;
      *)
        # 疑似串题 -> 5 秒后复判，两次一致才 kill
        sleep 5; res2=$(probe "$c" "$exp"); st2=${res2%% *}; head2=${res2#* }
        k="$c|$st|$head|$st2"; [ -n "${SEEN[$k]:-}" ] && continue; SEEN[$k]=1
        if [ "$st2" = "$st" ] && [ -n "$head" ] && [ "$head" = "$head2" ]; then
          echo "[$(date '+%F %T')] BAD    $c [$tag] $st expect_base=$exp got=$head（连续两次一致）<== 串题!" >> "$LOG"
          [ "$KILL" = "1" ] && { echo "[$(date '+%F %T')] KILL   $c" >> "$LOG"; docker kill "$c" >/dev/null 2>&1; }
        else
          echo "[$(date '+%F %T')] FLAKY  $c [$tag] 首次 $st got=$head，复判=$st2 got=$head2，不处理" >> "$LOG"
        fi ;;
    esac
  done
  sleep 15
done
