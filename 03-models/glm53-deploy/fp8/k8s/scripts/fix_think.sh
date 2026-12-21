#!/bin/bash
# 给 POD4 工作区加「关思维链」能力（幂等，可重复执行）
#   p.sh / d.sh（含 models/glm5 副本）: 新增 THINK_OFF / THINK_TPL / THINK_ARGS，参数区加 $THINK_ARGS
#   工作区: 生成 chat_template_nothink.jinja（<think> 可闭合版）
set -e
W=/public/home/__ACCOUNT__/glm53_pod4_ws
NS=daihw01fc0eccad
TPL=/public/ai_data/model/GLM-5.3-Channel-FP8-w8a8-1015/chat_template.jinja
cd "$W"

# ---------- 1. 备份 ----------
for f in p.sh d.sh; do
    [ -f "$f.bak1124thk" ] || cp -a "$f" "$f.bak1124thk"
done

# ---------- 2. 变量块（插在 option="" 之后） ----------
cat > /tmp/thk.txt <<'BLK'

# ---- 思维链：默认【关】（模板副本把 <think> 直接闭合，模型跳过思考过程）
#      up.sh --think 会把下面这行改成 THINK_OFF=0；单个请求也可带
#      "chat_template_kwargs":{"enable_thinking":true} 临时打开
THINK_OFF=${THINK_OFF:-1}
THINK_TPL=${THINK_TPL:-/public/home/__ACCOUNT__/glm53_pod4_ws/chat_template_nothink.jinja}
if [ "$THINK_OFF" = "1" ]; then
    THINK_ARGS="--chat-template $THINK_TPL --default-chat-template-kwargs {\"enable_thinking\":false}"
else
    THINK_ARGS=""
fi
BLK

for f in p.sh d.sh; do
    if ! grep -q 'THINK_OFF' "$f"; then
        sed -i '/^option=""$/r /tmp/thk.txt' "$f"
        echo "  inserted block -> $f"
    fi
    if ! grep -q 'THINK_ARGS' "$f"; then :; fi
    if ! grep -q '    \$THINK_ARGS' "$f"; then
        sed -i 's|^    \$RADIX_ARGS|    $THINK_ARGS \\\n    $RADIX_ARGS|' "$f"
        echo "  inserted arg    -> $f"
    fi
done

# ---------- 3. 同步 models/glm5（实际执行的是这份） ----------
cp -f p.sh models/glm5/p.sh
cp -f d.sh models/glm5/d.sh
echo "  synced -> models/glm5/{p,d}.sh"

# ---------- 4. 生成模板副本 ----------
P=$(kubectl get pods -n "$NS" -o custom-columns='N:.metadata.name,IP:.status.podIP' --no-headers | awk '$2=="172.20.2.64"{print $1}')
[ -n "$P" ] || { echo "[FAIL] 找不到 172.20.2.64 的 pod"; exit 1; }
# pod 里是 root，cp 后要把属主交回 __ACCOUNT__（pod 里没这个用户名，用数字 uid/gid），否则 ai01 侧改不动
MYUID=$(id -u __ACCOUNT__ 2>/dev/null || id -u)
MYGID=$(id -g __ACCOUNT__ 2>/dev/null || id -g)
kubectl exec "$P" -n "$NS" -- bash -c "cp -f $TPL $W/chat_template_nothink.jinja && chown $MYUID:$MYGID $W/chat_template_nothink.jinja && chmod 644 $W/chat_template_nothink.jinja && ls -ln $W/chat_template_nothink.jinja"

python3 /tmp/thk_patch.py || { echo "[FAIL] 模板打补丁失败"; exit 1; }

# ---------- 5. 校验 ----------
echo "--- 语法 ---"
for f in p.sh d.sh models/glm5/p.sh models/glm5/d.sh; do bash -n "$f" && echo "  OK $f"; done
echo "--- 变量/参数 ---"
grep -n 'THINK_OFF\|THINK_ARGS' p.sh d.sh | head -20
echo "--- 模板生成提示 ---"
grep -n 'enable_thinking' chat_template_nothink.jinja

# ---------- 6. 渲染对比（在 pod 里跑，用真 tokenizer） ----------
cat > "$W/_tplcheck.py" <<'PY'
from transformers import AutoTokenizer
p = '/public/ai_data/model/GLM-5.3-Channel-FP8-w8a8-1015'
tk = AutoTokenizer.from_pretrained(p, trust_remote_code=True)
tpl = open('/public/home/__ACCOUNT__/glm53_pod4_ws/chat_template_nothink.jinja', encoding='utf-8').read()
msgs = [{"role": "user", "content": "1+1等于几？"}]
a = tk.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True, chat_template=tpl)
b = tk.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True, chat_template=tpl, enable_thinking=False)
print('DEFAULT :', repr(a[-50:]))
print('NOTHINK :', repr(b[-50:]))
PY
kubectl exec "$P" -n "$NS" -- python3 "$W/_tplcheck.py" 2>&1 | tail -4
rm -f "$W/_tplcheck.py"

echo ""
echo "DONE  $W/chat_template_nothink.jinja  THINK_OFF=1"
