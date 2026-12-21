# Copyright (c) 2026 AIClusterBench Team
# SPDX-License-Identifier: MIT

"""Default parameter presets for the performance benchmark modes.

The three modes (standard / prefill / decode) are just **presets** — sensible
default values for ISL/OSL/prefix/warmups that the user can override
key-by-key from YAML. Nothing here is meant to be hardcoded: every value is a
fallback used only when the YAML config omits the corresponding key.

Resolution order for each parameter (first wins):
    YAML ``isl:``  →  ``$ISL`` env  →  mode preset  →  last-resort default

So a user can write::

    - name: inference_perf
      perf_mode: decode
      prefix_len: 8192        # overrides the decode preset's 1024
      osl: 2048               # overrides the decode preset's 1024

and everything else still comes from the decode preset.

Preset values are ported from the reference ``26Q3_infer_test`` scripts
(``bench_standard.sh`` / ``bench_prefill.sh`` / ``bench_decode.sh``); the
decode ``prefix`` was reconciled to the verified 1024 (review issue, the
earlier 32768 had no test basis). Engine/model-specific flags like
``--dsv4`` are NOT presets — they pass through ``model_profile``.
"""

from __future__ import annotations

from typing import Any, Dict

#: Per-mode default presets. Every field is overridable from YAML.
#:
#: - ``isl``      : random-input-len   (prompt length)
#: - ``osl``      : random-output-len  (completion length)
#: - ``prefix``   : random-prefix-len  (shared prefix; decode hits radix cache)
#: - ``warmups``  : --num-warmups      (decode pre-warms the cache)
_MODE_PRESETS: Dict[str, Dict[str, Any]] = {
    "standard": {
        "isl": 1024,
        "osl": 1024,
        "prefix": 0,
        "warmups": 0,
    },
    "prefill": {
        "isl": 1024,
        "osl": 1,
        "prefix": 0,
        "warmups": 0,
    },
    "decode": {
        "isl": 0,
        "osl": 1024,
        "prefix": 1024,   # 26Q3 verified value (bench_decode.sh:17)
        "warmups": 10,
    },
    # Agentic replay (InferenceX AgentX MVP via the aiperf engine). Trace
    # replay has no synthetic lengths — isl/osl/prefix are meaningless and
    # stay None so the agentic branch never feeds them to a command. All
    # agentic-specific knobs live in _RUN_DEFAULTS below (consumed only by
    # the agentic branch; the other modes ignore them).
    "agentic": {
        "isl": None,
        "osl": None,
        "prefix": None,
        "warmups": 0,
    },
}

#: Modes accepted by the ``perf_mode`` config key.
VALID_MODES = tuple(_MODE_PRESETS)

#: Top-level run defaults (also YAML-overridable). These don't vary by mode.
#:
#: NOTE: ``infer_backend`` / ``infer_endpoint`` — NOT ``backend`` / ``endpoint``.
#: ``backend`` is an acb meta-key (filtered by ``_system_meta`` in exec_cmd.py
#: before reaching measure()). The ``infer_`` prefix avoids that collision.
#: ``infer_backend`` → InferenceX ``--backend`` (API protocol: openai-chat etc.)
#: ``infer_endpoint`` → InferenceX ``--endpoint`` (e.g. /chat/completions)
_RUN_DEFAULTS: Dict[str, Any] = {
    "server_metrics": False,
    "metrics_url": None,
    "metrics_interval_sec": 2.0,
    "metrics_labels": None,
    "engine": "",
    "concurrency": [1],     # list — the op sweeps internally
    "num_prompts": 1000,    # per concurrency level
    "random_range_ratio": 1,
    "request_rate": "inf",
    "infer_backend": "openai-chat",
    "infer_endpoint": "/chat/completions",
    # 26Q3 表11 要求 P90/P99/Median。median 已在 _AGGREGATE_FIELDS(非分位);
    # 这里配分位数 [90, 99],传给 --metric-percentiles,驱动 _aggregate 动态
    # 采集 p90/p99 字段。用户可 YAML 覆盖(如 [99.9] 追加更细尾部)。
    "metric_percentiles": [90, 99],
    # 26Q3 6.3 节"数据数量=并发数*10":设为正整数后,每个 conc 级别的
    # num_prompts = conc * num_prompts_per_conc(覆盖上面的固定 num_prompts)。
    # None/0 = 关闭,沿用固定 num_prompts(默认行为,向后兼容)。
    "num_prompts_per_conc": None,
    # Per-subprocess timeout (seconds). 0 = no timeout (default — large
    # workloads may take hours). Honored by perf_benchmark._run_subprocess.
    # stability overrides this with its own fixed cap (see stability_benchmark).
    "timeout": 0,
    # ── agentic-only knobs (ignored by standard/prefill/decode) ──
    # Values verified against the InferenceX production replay command
    # (benchmark_lib.sh build_replay_cmd, 2026-09-09 pin) and the
    # inferencex-agentx-mvp scenario spec; see docs/proposals/
    # agentic-inference-integration.md §3/§4.
    "duration_seconds": 1800,        # profiling window; scenario floor 900s
    "warmup_requests_per_lane": 10,  # count-based cache-pressure warmup
    "warmup_grace_period": 1800,     # warmup 总时长上限（primer+加压合计）
    "trace_dataset": "auto",         # auto = pick 256k/full corpus by max_context
    "max_context_length": None,      # local: from service; remote: REQUIRED
    "server_metrics_urls": None,     # list; only for multi-worker clusters
    "allow_short_duration": False,   # True adds --unsafe-override (smoke only)
    "failed_request_threshold": 0.01,
    "sweep_state_reset": "none",     # none | wait_idle | restart (playbook-only)
    "corpus_offline": "auto",        # auto | always | never → HF_DATASETS_OFFLINE
    "service_gpu_count": None,       # remote/cluster GPU count (per_gpu divisor)
    "hf_home": None,                 # corpus HF_HOME (agentic-hf-cache staging;
                                     # None = inherit env / image-baked cache)
}

#: The keys that a mode preset contributes.
_PRESET_KEYS = ("isl", "osl", "prefix", "warmups")


def get_mode_preset(perf_mode: str) -> Dict[str, Any]:
    """Return the default preset dict for *perf_mode* or raise ``KeyError``."""
    if perf_mode not in _MODE_PRESETS:
        raise KeyError(
            f"Unknown perf_mode {perf_mode!r}. Valid modes: {', '.join(VALID_MODES)}."
        )
    # Return a copy so callers can't mutate the module-level preset.
    return dict(_MODE_PRESETS[perf_mode])


def get_run_defaults() -> Dict[str, Any]:
    """Return a copy of the top-level run defaults (YAML-overridable)."""
    return dict(_RUN_DEFAULTS)


def resolve_params(config: Dict[str, Any]) -> Dict[str, Any]:
    """Merge mode preset + YAML overrides + run defaults into one param dict.

    Resolution for preset keys (isl/osl/prefix/warmups):
        explicit YAML value (config[key]) > preset[perf_mode][key]
    Resolution for run keys (concurrency/num_prompts/...):
        explicit YAML value (config[key]) > _RUN_DEFAULTS[key]

    Returns a flat dict with all keys needed to build the InferenceX command.
    """
    perf_mode = config.get("perf_mode", "standard")
    preset = get_mode_preset(perf_mode)

    params: Dict[str, Any] = {"perf_mode": perf_mode}

    # Preset keys: YAML override wins over the mode preset.
    # Use `is not None` so explicit zero values such as prefix/warmups are
    # retained while framework-injected None values still use the preset.
    for key in _PRESET_KEYS:
        val = config.get(key)
        params[key] = val if val is not None else preset[key]

    # Run-level keys: YAML override wins over _RUN_DEFAULTS.
    for key, default in _RUN_DEFAULTS.items():
        val = config.get(key)
        params[key] = val if val is not None else default

    return params
