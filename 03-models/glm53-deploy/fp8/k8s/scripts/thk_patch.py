#!/usr/bin/env python3
# 给 GLM-5.3 的 chat_template 加一个 enable_thinking 开关
# 默认（不传 enable_thinking / 传 true）= 原行为：<|assistant|><think>  → 思考
# 传 enable_thinking=false              = <|assistant|><think></think>  → 直接作答
import sys

p = '/public/home/__ACCOUNT__/glm53_pod4_ws/chat_template_nothink.jinja'
s = open(p, encoding='utf-8').read()

old = "    <|assistant|>{{- '<think>' -}}"
new = ("    <|assistant|>{% if enable_thinking is defined and enable_thinking is false %}"
       "{{- '<think></think>' -}}{% else %}{{- '<think>' -}}{% endif %}")

n = s.count(old)
if n != 1:
    print('TPL_PATCH_FAIL count=%d' % n)
    sys.exit(1)

open(p + '.bak', 'w', encoding='utf-8').write(s)
open(p, 'w', encoding='utf-8').write(s.replace(old, new))
print('TPL_PATCHED')
