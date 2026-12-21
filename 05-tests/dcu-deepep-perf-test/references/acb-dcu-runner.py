#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
DeepEP Dispatch / Combine 性能基准（海光 DCU / ROCm，acb 可直接调用）

用途
----
本脚本是 aiclusterbench `deepep_perf` 基准的 DCU 版 runner：acb 通过
`vendors/dcu/benchmarks/native/deepep/` 里的子类把本脚本当成 vendor test_script
调用，参数按 `--key value` 传入，stdout 由 acb 的
`benchmarks/communication/deepep/parser.py` 解析（对齐官方 DeepEP
`tests/elastic/test_ep.py` 的行格式）。

kernel 语义（与 4.2 节口径一致）
-------------------------------
  num_tokens = 4096 → normal kernel（记 Dispatch/Combine 带宽 GB/s）
  num_tokens = 128  → low_latency kernel（记 Dispatch/Combine 时延 us）

进程模型（与 acb launcher 约定一致）
-----------------------------------
  acb 用 mpirun -hostfile（slots=1）在每个节点起 1 个 driver；
  driver 再 spawn 本节点 num_processes 个 worker（1 worker = 1 卡）。
  环境变量：RANK(node) / WORLD_SIZE(节点数) / MASTER_ADDR / MASTER_PORT。

指标定义（写进报告时要注明口径）
--------------------------------
  SU(scale-up) 字节：本卡发往**同节点**各 rank 的 token × hidden × elem 字节
  SO(scale-out) 字节：本卡发往**远端节点**的 token，按每个远端节点计一次
                       （RDMA 下同节点内由 NVLink 二次分发，不重复计）
  带宽 = 字节 / 中位时延；时延取 50 次预热 + 50 次测量的中位数（官方 bench 口径）
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time

# NVSHMEM QP depth 必须在 import deep_ep 之前设置（low_latency 需要）
_DEFAULT_QP_DEPTH = 1024


def _parse_args(argv=None):
    p = argparse.ArgumentParser(add_help=True)
    # ── 形状 / 数据面（对应 4.2 参数面）─────────────────────────────
    p.add_argument("--num-tokens", type=int, default=4096)
    p.add_argument("--hidden", type=int, default=5120)
    p.add_argument("--num-experts", type=int, default=384)
    p.add_argument("--num-topk", type=int, default=6)
    # ── 编排 ────────────────────────────────────────────────────────
    p.add_argument("--num-processes", type=int, default=4, help="每节点 worker 数")
    p.add_argument("--num-warmups", type=int, default=50)
    p.add_argument("--num-iters", type=int, default=50)
    p.add_argument("--num-sms", type=int, default=0, help="0 = auto")
    p.add_argument("--seed", type=int, default=0)
    # ── flags（store_true）─────────────────────────────────────────
    p.add_argument("--skip-check", action="store_true")
    p.add_argument("--test-first-only", action="store_true")
    p.add_argument("--deterministic", action="store_true")
    # ── 内部：worker 模式 ──────────────────────────────────────────
    p.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    p.add_argument("--local-rank", type=int, default=0, help=argparse.SUPPRESS)
    return p.parse_args(argv)


# ======================================================================
# worker：真正跑 DeepEP 的进程
# ======================================================================
def _run_worker(args):
    import torch
    import torch.distributed as dist

    node_rank = _node_rank()
    num_nodes = _num_nodes()
    local_rank = args.local_rank
    nproc = args.num_processes
    world = num_nodes * nproc
    gr = node_rank * nproc + local_rank

    os.environ.setdefault("MASTER_ADDR", "1.2.3.4")
    os.environ.setdefault("MASTER_PORT", "29500")
    os.environ.setdefault("RANK", str(node_rank))
    os.environ.setdefault("WORLD_SIZE", str(num_nodes))

    torch.cuda.set_device(local_rank)
    dist.init_process_group(
        backend="nccl",
        init_method="env://",
        world_size=world,
        rank=gr,
    )

    import deep_ep
    from deep_ep import Buffer

    T = args.num_tokens
    H = args.hidden
    E = args.num_experts
    K = args.num_topk
    low_latency = T <= 128

    if E % world != 0:
        raise RuntimeError(f"num_experts({E}) % world_size({world}) != 0")

    dev = torch.cuda.current_device()
    torch.manual_seed(args.seed + gr)
    x = torch.randn((T, H), dtype=torch.bfloat16, device="cuda")
    topk_idx = torch.randint(0, E, (T, K), dtype=torch.int64, device="cuda")
    topk_weights = torch.softmax(
        torch.randn((T, K), dtype=torch.float32, device="cuda"), dim=-1
    )

    group = dist.group.WORLD
    hidden_bytes = H * 2  # bf16

    # ── buffer 尺寸：沿用 sglang 对该 build 的口径 ──────────────
    num_nvl_bytes, num_rdma_bytes = 0, 0
    if not low_latency:
        for cfg in (
            Buffer.get_dispatch_config(world),
            Buffer.get_combine_config(world),
        ):
            num_nvl_bytes = max(
                cfg.get_nvl_buffer_size_hint(hidden_bytes, world), num_nvl_bytes
            )
            num_rdma_bytes = max(
                cfg.get_rdma_buffer_size_hint(hidden_bytes, world), num_rdma_bytes
            )
        # normal 模式：QP 数与 SM 数一致（对齐官方 test_internode.py）
        num_qps_per_rank = args.num_sms or Buffer.num_sms
    else:
        os.environ["NVSHMEM_QP_DEPTH"] = str(
            max(_DEFAULT_QP_DEPTH, 2 * (T + 1))
        )
        num_rdma_bytes = Buffer.get_low_latency_rdma_size_hint(
            T, H, world, E, num_topk=K
        )
        # low_latency：QP 数 = 每 rank 专家数（对齐官方 test_low_latency.py）
        num_qps_per_rank = E // world

    buffer = Buffer(
        group,
        num_nvl_bytes,
        num_rdma_bytes,
        low_latency_mode=low_latency,
        num_qps_per_rank=num_qps_per_rank,
        explicitly_destroy=True,
        # 跨节点必须走 peer-memory fabric（否则 IPC handle 在远端非法）
        allow_mnnvl=(num_nodes > 1) or os.getenv("DEEPEP_ALLOW_MNNVL", "0") == "1",
    )
    # 不覆盖 num_sms：本 build 默认 24，超过会踩 kernel 的 SM 假设（VMFault）
    if args.num_sms:
        buffer.set_num_sms(args.num_sms)
    if low_latency and hasattr(buffer, "clean_low_latency_buffer"):
        buffer.clean_low_latency_buffer(T, H, E)

    # ── 同/跨节点字节数 ────────────────────────────────────────
    node_of = [r // nproc for r in range(world)]
    my_node = node_of[gr]

    def _split_bytes(is_token_in_rank):
        """返回 (su_bytes, so_bytes)：本卡视角。"""
        same = [r for r in range(world) if node_of[r] == my_node]
        su_tok = is_token_in_rank[:, same].sum().item()
        so_tok = 0
        for n in set(node_of):
            if n == my_node:
                continue
            ranks = [r for r in range(world) if node_of[r] == n]
            so_tok += is_token_in_rank[:, ranks].any(dim=1).sum().item()
        return su_tok * hidden_bytes, so_tok * hidden_bytes

    # ── 计时工具 ──────────────────────────────────────────────
    def _bench(fn, warmups, iters):
        for _ in range(warmups):
            fn()
        torch.cuda.synchronize()
        dist.barrier()
        samples = []
        for _ in range(iters):
            s = torch.cuda.Event(enable_timing=True)
            e = torch.cuda.Event(enable_timing=True)
            s.record()
            fn()
            e.record()
            e.synchronize()
            samples.append(s.elapsed_time(e))
        samples.sort()
        return samples[len(samples) // 2] * 1000.0  # ms → us

    result = {}

    if not low_latency:
        # ---------------- normal kernel ----------------
        (
            num_tokens_per_rank,
            num_tokens_per_rdma_rank,
            num_tokens_per_expert,
            is_token_in_rank,
            _ev,
        ) = buffer.get_dispatch_layout(topk_idx, E)

        su_bytes, so_bytes = _split_bytes(is_token_in_rank)

        def _dispatch():
            kwargs = dict(
                num_tokens_per_rank=num_tokens_per_rank,
                is_token_in_rank=is_token_in_rank,
                num_tokens_per_expert=num_tokens_per_expert,
                topk_idx=topk_idx,
                topk_weights=topk_weights,
                async_finish=False,
            )
            if num_tokens_per_rdma_rank is not None:
                kwargs["num_tokens_per_rdma_rank"] = num_tokens_per_rdma_rank
            try:
                return buffer.dispatch(x, expert_alignment=1, **kwargs)
            except TypeError:
                return buffer.dispatch(x, **kwargs)

        # 先跑一次拿 handle（combine 复用）
        recv_x, _, _, _, handle, _ev = _dispatch()
        torch.cuda.synchronize()

        d_us = _bench(_dispatch, args.num_warmups, args.num_iters)

        def _combine():
            return buffer.combine(recv_x, handle=handle)

        c_us = _bench(_combine, args.num_warmups, args.num_iters)
        result = dict(op1="dispatch", op2="combine",
                      su_bytes=float(su_bytes), so_bytes=float(so_bytes),
                      lat1=d_us, lat2=c_us,
                      marker1="*", marker2="@", aux="copy")
    else:
        # ---------------- low_latency kernel ----------------
        (_, _, _, is_token_in_rank, _ev) = buffer.get_dispatch_layout(topk_idx, E)
        su_bytes, so_bytes = _split_bytes(is_token_in_rank)

        def _ll_dispatch():
            return buffer.low_latency_dispatch(
                x, topk_idx, topk_weights, T, E,
                quant_type=0, quant_group_size=0, fp8_round_scale=False,
                async_finish=False, return_recv_hook=False,
            )

        recv_x, recv_count, handle, _ev, _hook = _ll_dispatch()
        torch.cuda.synchronize()

        d_us = _bench(_ll_dispatch, args.num_warmups, args.num_iters)

        def _ll_combine():
            return buffer.low_latency_combine(
                recv_x, topk_idx, topk_weights,
                handle, packed_recv_count=recv_count,
                async_finish=False, return_recv_hook=False,
            )

        c_us = _bench(_ll_combine, args.num_warmups, args.num_iters)
        result = dict(op1="cached dispatch", op2="reduced combine",
                      su_bytes=float(su_bytes), so_bytes=float(so_bytes),
                      lat1=d_us, lat2=c_us,
                      marker1="#", marker2="+", aux="reduce")

    # ── 汇总到 rank0，由它打印所有 rank 的行（parser 按行聚合）──
    stat = torch.tensor(
        [result["lat1"], result["lat2"], result["su_bytes"], result["so_bytes"]],
        dtype=torch.float64, device="cuda",
    )
    gathered = [torch.zeros_like(stat) for _ in range(world)]
    dist.all_gather(gathered, stat)

    if gr == 0:
        print(f"> Ranks: {num_nodes} x {nproc}")
        print(f"> Tokens: {T} (max: {T}), hidden: {H}")
        print(f"> Experts: {E // world}/{E}")
        print("> Testing with do_handle_copy=0, expert_alignment=1, "
              "use_fp8_dispatch=0, num_bias=0")
        for r, t in enumerate(gathered):
            l1, l2, sub, sob = t.tolist()
            b_su = sub / 1e9
            b_so = sob / 1e9
            bw1_su = b_su / (l1 / 1e6) if l1 > 0 else 0.0
            bw2_su = b_su / (l2 / 1e6) if l2 > 0 else 0.0
            bw1_so = b_so / (l1 / 1e6) if l1 > 0 else 0.0
            bw2_so = b_so / (l2 / 1e6) if l2 > 0 else 0.0
            print(f"  {result['marker1']} EP: {r:3d}/{world:3d} | "
                  f"{result['op1']}: {bw1_so:.3f} GB/s (SO), {bw1_su:.3f} GB/s (SU), "
                  f"{l1:.3f} us, {int(sub + sob)} bytes | "
                  f"{result['aux']}: 0.000 GB/s, 0.000 us", flush=True)
            print(f"  {result['marker2']} EP: {r:3d}/{world:3d} | "
                  f"{result['op2']}: {bw2_so:.3f} GB/s (SO), {bw2_su:.3f} GB/s (SU), "
                  f"{l2:.3f} us, {int(sub + sob)} bytes | "
                  f"{result['aux']}: 0.000 GB/s, 0.000 us", flush=True)

    dist.barrier()
    dist.destroy_process_group()
    try:
        buffer.destroy()
    except Exception:
        pass
    return 0


# ======================================================================
# driver：每节点一个（mpirun slots=1 拉起），spawn 本节点 worker
# ======================================================================
def _node_rank() -> int:
    """节点序号：acb 直启时看 RANK，mpirun 拉起时看 OMPI/PMI。"""
    for key in ("RANK", "OMPI_COMM_WORLD_RANK", "PMI_RANK", "SLURM_NODEID"):
        value = os.environ.get(key)
        if value not in (None, ""):
            try:
                return int(value)
            except ValueError:
                continue
    return 0


def _num_nodes() -> int:
    for key in ("WORLD_SIZE", "OMPI_COMM_WORLD_SIZE", "PMI_SIZE", "SLURM_NNODES"):
        value = os.environ.get(key)
        if value not in (None, ""):
            try:
                return int(value)
            except ValueError:
                continue
    return 1


def _run_driver(args):
    node_rank = _node_rank()
    num_nodes = _num_nodes()
    nproc = args.num_processes

    os.environ.setdefault("MASTER_ADDR", "1.2.3.4")
    os.environ.setdefault("MASTER_PORT", "29500")
    if node_rank == 0 and os.environ.get("MASTER_ADDR") in ("1.2.3.4", "localhost"):
        pass

    env = dict(os.environ)
    env["RANK"] = str(node_rank)
    env["WORLD_SIZE"] = str(num_nodes)

    procs = []
    for lr in range(nproc):
        cmd = [sys.executable, os.path.abspath(__file__), "--worker",
               "--local-rank", str(lr)]
        for k in ("num_tokens", "hidden", "num_experts", "num_topk",
                  "num_processes", "num_warmups", "num_iters", "num_sms", "seed"):
            cmd += ["--" + k.replace("_", "-"), str(getattr(args, k))]
        if args.skip_check:
            cmd.append("--skip-check")
        if args.test_first_only:
            cmd.append("--test-first-only")
        if args.deterministic:
            cmd.append("--deterministic")
        procs.append(subprocess.Popen(cmd, env=env))

    rc = 0
    for p in procs:
        r = p.wait()
        rc = rc or r
    return rc


def main():
    args = _parse_args()
    if args.worker:
        return _run_worker(args)
    return _run_driver(args)


if __name__ == "__main__":
    sys.exit(main())
