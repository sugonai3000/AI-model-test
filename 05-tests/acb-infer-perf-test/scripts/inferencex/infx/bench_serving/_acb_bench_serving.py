#!/usr/bin/env python3
"""ACB → InferenceX 适配入口。

背景
----
acb（aiclusterbench）固定以 ``python <file> <args>`` 的形式调用压测脚本，
见 ``perf_benchmark.py::_build_command``::

    cmd = [sys.executable, bench_serving, "--backend", ..., ]

但 InferenceX 官方 ``benchmark_serving.py`` 内部使用**包内相对导入**
（``from .backend_request_func import ...`` / ``from .benchmark_outcome import ...``），
直接按文件路径执行会抛
``ImportError: attempted relative import with no known parent package``。

本文件的作用就是把官方脚本按**包模块**方式加载，再把命令行参数原样转发，
从而在不修改官方源码的前提下满足 acb 的调用契约。

用法
----
把 acb 配置里的 ``inferencex_path`` 指向本文件即可，其余参数由 acb 自己拼::

    inference:
      inferencex_path: /public/home/USER/1030/inferencex/inferencex-e2e/infx/bench_serving/_acb_bench_serving.py

注意
----
1. 本文件必须与官方 ``benchmark_serving.py`` 放在**同一目录**，
   这样 ``agentic_parser`` 里 ``Path(inferencex_path).parents[2]`` 推算出的
   仓库根与直接用官方脚本时完全一致。
2. 依赖仅用标准库（runpy/os/sys），不引入任何额外包。
"""

import os
import runpy
import sys

#: 官方脚本所在包（相对于本文件）
_TARGET_MODULE = "infx.bench_serving.benchmark_serving"

_HERE = os.path.dirname(os.path.abspath(__file__))
# _HERE = <repo>/inferencex-e2e/infx/bench_serving
# 往上两级 = <repo>/inferencex-e2e，即包 infx 的父目录，必须进 sys.path
_PKG_ROOT = os.path.abspath(os.path.join(_HERE, os.pardir, os.pardir))


def main() -> int:
    if _PKG_ROOT not in sys.path:
        sys.path.insert(0, _PKG_ROOT)

    try:
        runpy.run_module(_TARGET_MODULE, run_name="__main__", alter_sys=True)
    except ImportError as exc:  # 依赖缺失时给出可执行的提示
        sys.stderr.write(
            "[acb-entry] 无法加载 %s：%s\n"
            "[acb-entry] 请确认 sys.path 含 %s，且 aiohttp/tqdm/"
            "transformers/huggingface_hub/numpy 已安装\n"
            % (_TARGET_MODULE, exc, _PKG_ROOT)
        )
        return 127
    return 0


if __name__ == "__main__":
    sys.exit(main())
