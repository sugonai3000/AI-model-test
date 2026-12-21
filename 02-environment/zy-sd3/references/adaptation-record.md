# zy-sd3 · 原始适配记录摘录

> 来源：D://sugon//客户现场//客户现场适配记录.md 第 2456-2686 行，仅作排障与测试命令参考。

# SD3
## 环境安装
**容器：sd3**

```shell
python3 -m pip install -i https://pypi.tuna.tsinghua.edu.cn/simple ftfy

# 检查依赖
python3 -m pip list | grep -iE "diffusers|transformers|accelerate|safetensors|sentencepiece|torch|numpy|pillow|huggingface"

for m in transformers safetensors sentencepiece google.protobuf ftfy; do printf "%-16s " $m; python3 -c "import $m;print(getattr($m,'__version__','ok'))" 2>&1 | tail -1; done


```

## 下载权重
```shell
cd /workspace/zy_ws/sd3
nohup modelscope download --model AI-ModelScope/stable-diffusion-3-medium-diffusers --local_dir /workspace/zy_ws/sd3/models/sd3-medium > logs/download.log 2>&1 &
```

## 测试脚本
sd3_gen.py
```python
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""SD3-Medium 图像生成测试。

所有测试参数由命令行传入，代码里不硬编码任何 prompt / 分辨率 / 步数。

单分辨率：
  python3 sd3_gen.py --prompt "A ceramic teapot on a wooden table" \
      --size 1024x1024 --steps 28 --guidance 7.0 --seed 42

多分辨率一次跑完（每档都计时、都存图）：
  python3 sd3_gen.py --prompt "..." --size 1024x1024 2048x2048 --steps 28 --seed 42

先 warmup 再计时（benchmark 必须，首轮含预热会偏慢）：
  python3 sd3_gen.py --prompt "..." --size 1024x1024 --warmup 1 --repeats 3

随机 seed（每次不同，用于多样性抽样）：
  python3 sd3_gen.py --prompt "..." --size 2048x2048 --seed -1

只改提示词跑一批，把结果记到 json：
  python3 sd3_gen.py --prompt "..." --size 1024x1024 --json-out run.json
"""

import argparse
import json
import os
import sys
import time

import torch
from diffusers import StableDiffusion3Pipeline

DTYPES = {"fp16": torch.float16, "fp32": torch.float32, "bf16": torch.bfloat16}


def parse_size(text):
    """'1024x1024' / '1024*1024' / '1024' -> (width, height)"""
    t = text.lower().replace("*", "x").replace(",", "x").strip()
    if "x" in t:
        w, h = t.split("x", 1)
        return int(w), int(h)
    v = int(t)
    return v, v


def build_parser():
    p = argparse.ArgumentParser(
        description="SD3-Medium 推理测试（参数全部命令行传入）",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    p.add_argument("--prompt", required=True, help="正向提示词，需加引号")
    p.add_argument("--negative-prompt", default="", help="负向提示词")
    p.add_argument("--size", nargs="+", default=["1024x1024"],
                   help="一个或多个分辨率，如 1024x1024 2048x2048")
    p.add_argument("--steps", type=int, default=28, help="采样步数")
    p.add_argument("--guidance", type=float, default=7.0, help="CFG 强度")
    p.add_argument("--seed", type=int, default=42,
                   help="随机种子；-1 表示不固定（每次随机）")
    p.add_argument("--repeats", type=int, default=1, help="每个分辨率的计时轮数")
    p.add_argument("--warmup", type=int, default=0, help="正式计时前的预热轮数（不计时、不存图）")
    p.add_argument("--model", default="/workspace/zy_ws/sd3/models/sd3-medium", help="模型目录")
    p.add_argument("--variant", default="fp16", help="权重变体：fp16 / fp32 / 空字符串")
    p.add_argument("--dtype", default="fp16", choices=sorted(DTYPES), help="推理精度")
    p.add_argument("--device", default="cuda", help="cuda / cpu")
    p.add_argument("--out", default="/workspace/zy_ws/sd3/outputs", help="输出目录")
    p.add_argument("--prefix", default="sd3", help="输出文件名前缀")
    p.add_argument("--json-out", default="", help="把结果汇总写成 json 的路径")
    p.add_argument("--quiet", action="store_true", help="关闭 diffusers 进度条")
    return p


def main():
    args = build_parser().parse_args()

    os.environ.setdefault("TOKENIZERS_PARALLELISM", "false")
    os.makedirs(args.out, exist_ok=True)

    dtype = DTYPES[args.dtype]
    sizes = [parse_size(s) for s in args.size]

    print(f"[params] prompt     = {args.prompt}")
    if args.negative_prompt:
        print(f"[params] negative   = {args.negative_prompt}")
    print(f"[params] sizes      = {[f'{w}x{h}' for w, h in sizes]}")
    print(f"[params] steps={args.steps} guidance={args.guidance} "
          f"seed={args.seed} warmup={args.warmup} repeats={args.repeats}")
    print(f"[params] model={args.model} dtype={args.dtype} variant={args.variant or '(none)'}")

    # ---- 加载 ----
    t = time.time()
    load_kwargs = dict(torch_dtype=dtype)
    if args.variant:
        load_kwargs["variant"] = args.variant
    try:
        pipe = StableDiffusion3Pipeline.from_pretrained(args.model, **load_kwargs)
    except Exception as exc:  # fp16 变体不存在时回落到默认权重
        if args.variant:
            print(f"[warn] variant={args.variant} 加载失败（{type(exc).__name__}），回落到默认权重")
            pipe = StableDiffusion3Pipeline.from_pretrained(args.model, torch_dtype=dtype)
        else:
            raise
    load_s = time.time() - t
    pipe = pipe.to(args.device)
    if args.quiet:
        pipe.set_progress_bar_config(disable=True)
    print(f"[load]   {load_s:.2f}s  resident={torch.cuda.memory_allocated() / 2**30:.2f} GiB")

    run_kwargs = dict(prompt=args.prompt, num_inference_steps=args.steps,
                      guidance_scale=args.guidance)
    if args.negative_prompt:
        run_kwargs["negative_prompt"] = args.negative_prompt

    results = []
    for width, height in sizes:
        tag = f"{width}x{height}"
        # 预热：同参数跑，不计时、不存图
        for k in range(args.warmup):
            gen = (torch.Generator(device=args.device).manual_seed(args.seed)
                   if args.seed >= 0 else None)
            torch.cuda.synchronize()
            pipe(height=height, width=width, generator=gen, **run_kwargs)
            torch.cuda.synchronize()
            print(f"[warmup] {tag} #{k + 1}/{args.warmup} done")

        for k in range(args.repeats):
            if args.device.startswith("cuda"):
                torch.cuda.empty_cache()
                torch.cuda.reset_peak_memory_stats()
            seed = args.seed
            gen = torch.Generator(device=args.device).manual_seed(seed) if seed >= 0 else None

            torch.cuda.synchronize() if args.device.startswith("cuda") else None
            t0 = time.time()
            img = pipe(height=height, width=width, generator=gen, **run_kwargs).images[0]
            torch.cuda.synchronize() if args.device.startswith("cuda") else None
            dt = time.time() - t0

            peak = (torch.cuda.max_memory_allocated() / 2**30
                    if args.device.startswith("cuda") else 0.0)
            seed_part = f"seed{seed}" if seed >= 0 else "seedrand"
            suffix = "" if args.repeats == 1 else f"_r{k + 1}"
            path = os.path.join(args.out, f"{args.prefix}_{tag}_{seed_part}{suffix}.png")
            img.save(path)
            size_b = os.path.getsize(path)

            print(f"[{tag} r{k + 1}] E2E={dt:.2f}s  peak={peak:.2f} GiB  "
                  f"file={size_b} bytes  -> {path}")
            results.append({"size": tag, "width": width, "height": height, "rep": k + 1,
                            "e2e_s": round(dt, 3), "peak_gib": round(peak, 3),
                            "file": path, "bytes": size_b, "seed": seed})

    print("\n=== 汇总 ===")
    print(f"{'分辨率':>12} {'轮次':>4} {'E2E(s)':>8} {'峰值(GiB)':>10} {'文件(B)':>10}")
    for r in results:
        print(f"{r['size']:>12} {r['rep']:>4} {r['e2e_s']:>8.2f} {r['peak_gib']:>10.2f} {r['bytes']:>10d}")

    summary = {
        "prompt": args.prompt,
        "negative_prompt": args.negative_prompt,
        "steps": args.steps,
        "guidance": args.guidance,
        "seed": args.seed,
        "model": args.model,
        "dtype": args.dtype,
        "variant": args.variant,
        "load_s": round(load_s, 3),
        "warmup": args.warmup,
        "results": results,
        "torch": torch.__version__,
        "device_name": (torch.cuda.get_device_name(0)
                        if args.device.startswith("cuda") and torch.cuda.is_available() else "cpu"),
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
    }
    if args.json_out:
        with open(args.json_out, "w") as f:
            json.dump(summary, f, indent=2, ensure_ascii=False)
        print(f"[json] {args.json_out}")

    return 0


if __name__ == "__main__":
    sys.exit(main())

```
## 测试命令
```shell
mkdir -p /workspace/zy_ws/sd3/outputs

python3 sd3_gen.py \
  --prompt "A ceramic teapot on a wooden table, studio lighting, photorealistic, sharp focus, high detail" \
  --size 1024x1024 \
  --steps 28 --guidance 7.0 --seed 42 --prefix sd3 --quiet

```
![[Pasted image 20261210152744.png]]
![[Pasted image 20261210152841.png]]

```shell
python3 sd3_gen.py \
  --prompt "A ceramic teapot on a wooden table, studio lighting, photorealistic, sharp focus, high detail" \
  --size 2048x2048 \
  --steps 28 --guidance 7.0 --seed 55 --prefix sd3 --quiet
```
![[Pasted image 20261210153335.png]]
![[Pasted image 20261210153402.png]]
