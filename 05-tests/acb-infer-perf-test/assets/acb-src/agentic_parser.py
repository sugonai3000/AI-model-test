# Copyright (c) 2026 AIClusterBench Team
# SPDX-License-Identifier: MIT

"""Agentic replay (InferenceX AgentX MVP) — command build + artifact parsing.

Everything that knows about the aiperf CLI flags or the aiperf export JSON
schema lives in this one module (schema isolation: upstream is an unfrozen
MVP; on a submodule bump only this file and its fixture tests change).

Flag set mirrors the InferenceX production replay command
(``benchmark_lib.sh build_replay_cmd``) and the ``inferencex-agentx-mvp``
scenario spec, both verified at the aiperf ``754356e9`` pin.

Export schema references (aiperf ``754356e9``):
- ``src/aiperf/common/models/export_models.py`` — ``JsonExportData``
  (SCHEMA_VERSION 1.4): every metric is a nested block
  ``{"unit": ..., "avg": ..., "p50": ..., "p90": ..., "p99": ...}``
  (mean == ``avg``, median == ``p50``; there is no ``mean``/``median`` key).
- ``src/aiperf/exporters/metrics_json_exporter.py`` — top-level
  ``metadata.submission_valid`` / ``submission_invalid_reasons`` /
  ``metric_duration_coverage`` (scenario runs only).
- ``src/aiperf/server_metrics/json_exporter.py`` + ``docs/server-metrics/
  server-metrics-json-schema.md`` — series keyed by RAW Prometheus metric
  names (``vllm:gpu_cache_usage_perc``, ``sglang:cache_hit_rate``, ...);
  no derived ``gpu_cache_hit_rate`` key exists in the export.
- ``docs/reference/json-export-schema.md`` — official guidance: missing
  fields mean "metric not applicable", ignore unknown fields.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any, Dict, List, Optional

from aiclusterbench.common.utils.logger import ACBLogger

logger = ACBLogger.create_logger(__name__)

#: Artifact filenames written under ``--output-artifact-dir``
#: (aiperf ``src/aiperf/config/artifacts.py``).
PROFILE_EXPORT_JSON = "profile_export_aiperf.json"
SERVER_METRICS_EXPORT_JSON = "server_metrics_export.json"

#: Fixed flag values, aligned with the InferenceX production command.
#: Cross-chip comparability requires the same seed + corpus → byte-identical
#: request streams (theoretical_cache_hit_rate must match across chips).
_RANDOM_SEED = "42"
_TRAJECTORY_START_MIN_RATIO = "0.25"
_TRAJECTORY_START_MAX_RATIO = "0.75"
_WARMUP_GRACE_PERIOD = "1800"
_TRACE_IDLE_GAP_CAP = "300"
_NUM_DATASET_ENTRIES = "393"
_SLICE_DURATION = "1.0"
_SCENARIO_DURATION_FLOOR = 900

#: Full corpus vs 256k-filtered variant (corpus v1.0, 2026-06-21 build).
_DATASET_FULL = "semianalysis_cc_traces_weka_062126"
_DATASET_256K = "semianalysis_cc_traces_weka_062126_256k"
#: Explicit trace_dataset whitelist = every date-pinned semianalysis corpus
#: registered under public_dataset_loader in aiperf's plugins.yaml (rolling
#: aliases like `semianalysis_cc_traces_weka` and the no-subagents legacy
#: corpus are deliberately excluded — they drift across corpus rebuilds).
_DATASET_ALIASES = frozenset({
    _DATASET_FULL, _DATASET_256K,
    # Older corpus builds kept loadable by the scenario's require_loader.
    "semianalysis_cc_traces_weka_with_subagents",
    "semianalysis_cc_traces_weka_with_subagents_256k",
    "semianalysis_cc_traces_weka_with_subagents_060226",
    "semianalysis_cc_traces_weka_with_subagents_060226_256k",
    "semianalysis_cc_traces_weka_with_subagents_060526",
    "semianalysis_cc_traces_weka_with_subagents_060526_256k",
    "semianalysis_cc_traces_weka_with_subagents_060826",
    "semianalysis_cc_traces_weka_with_subagents_060826_256k",
    "semianalysis_cc_traces_weka_061326",
    "semianalysis_cc_traces_weka_061326_256k",
    "semianalysis_cc_traces_weka_061526",
    "semianalysis_cc_traces_weka_061526_256k",
})

#: 256k context boundary for the ``trace_dataset: auto`` corpus choice.
_CTX_256K = 262144


def resolve_aiperf_cli(config: Dict[str, Any]) -> Optional[str]:
    """Locate the aiperf CLI entry point.

    Resolution order: explicit ``aiperf_cli`` config key → ``$AIPERF_CLI``
    env → ``PATH`` lookup (venv-free images install aiperf into the shared
    site-packages) → image-baked venv (``/opt/aiperf-venv/bin/aiperf``,
    legacy images) → bare-metal lazy venv inside the InferenceX checkout
    (derived from the ``inferencex_path`` benchmark_serving.py path).
    Returns None when no candidate exists — the caller fails loudly with
    setup guidance.
    """
    candidates: List[str] = []
    explicit = config.get("aiperf_cli")
    if explicit:
        candidates.append(str(explicit))
    env_cli = os.environ.get("AIPERF_CLI")
    if env_cli:
        candidates.append(env_cli)
    import shutil

    path_cli = shutil.which("aiperf")
    if path_cli:
        candidates.append(path_cli)
    candidates.append("/opt/aiperf-venv/bin/aiperf")
    bench_serving = str(config.get("inferencex_path") or "")
    if bench_serving:
        # <repo>/utils/bench_serving/benchmark_serving.py → <repo>/utils/aiperf
        repo = Path(bench_serving).resolve().parents[2]
        candidates.append(str(repo / "utils" / "aiperf" / ".venv" / "bin" / "aiperf"))
    for cand in candidates:
        if cand and os.access(cand, os.X_OK):
            return cand
    return None


def resolve_trace_dataset(params: Dict[str, Any]) -> str:
    """Resolve ``trace_dataset`` to an explicit corpus alias.

    ``auto`` picks the full corpus when the service context window covers
    256k, else the 256k-filtered variant (traces that overflow the server's
    max context are dropped deterministically by aiperf, so a smaller
    variant keeps more of the corpus alive). Unknown aliases are a config
    validation error (config.py); here we fall back to the 256k variant.
    """
    dataset = params.get("trace_dataset") or "auto"
    if dataset != "auto":
        return str(dataset)
    try:
        max_ctx = int(params.get("max_context_length") or 0)
    except (TypeError, ValueError):
        max_ctx = 0
    return _DATASET_FULL if max_ctx >= _CTX_256K else _DATASET_256K


#: File names that make a directory a usable tokenizer source. SentencePiece
#: families ship ``tokenizer.model``/``spiece.model`` instead of a JSON.
_TOKENIZER_FILES = (
    "tokenizer.json", "tokenizer_config.json", "vocab.json", "vocab.txt",
    "tokenizer.model", "spiece.model", "sentencepiece.bpe.model",
)


def _is_local_path(value: str) -> bool:
    """True for values that address the filesystem rather than the Hub.

    ``owner/name`` (a Hub repo id) also contains a separator, so only
    absolute paths, ``~`` and explicit ``./`` / ``../`` forms count.
    """
    v = str(value or "").strip()
    return bool(v) and (
        os.path.isabs(v) or v.startswith(("./", "../", "~"))
    )


def preflight_agentic_inputs(
    model: str,
    tokenizer_path: str,
    *,
    hf_home: Optional[str] = None,
) -> List[str]:
    """Check the inputs aiperf resolves itself, before a run burns its budget.

    aiperf loads ``--model``/``--tokenizer`` as HuggingFace identifiers: a
    local path works only while the directory is visible *in the environment
    the benchmark runs in*, and when it is not, transformers reports it as
    ``Repo id must be in the form 'repo_name' or 'namespace/repo_name'`` —
    which points at the wrong cause. Likewise a configured ``hf_home`` that
    is absent silently turns the corpus into a Hub download that an internal
    (offline) host cannot serve. Both failures surface minutes into a run
    that was going to be discarded anyway, so they are checked up front.

    Returns a list of problem strings (empty = clear to run). The caller
    fails the point with them; this function stays pure for tests.
    """
    problems: List[str] = []
    for label, value in (("model", model), ("tokenizer_path", tokenizer_path)):
        v = str(value or "").strip()
        if not _is_local_path(v):
            continue
        path = os.path.expanduser(v)
        if not os.path.isdir(path):
            problems.append(
                f"{label} '{v}' is a local path but is not a directory here. "
                f"aiperf loads model/tokenizer paths itself and, when the "
                f"directory is missing, reports it as \"Repo id must be in "
                f"the form 'repo_name' or 'namespace/repo_name'\". Mount the "
                f"directory into the environment that runs the benchmark "
                f"(services[].volumes in the container form) or use a Hub "
                f"repo id."
            )
        elif label == "tokenizer_path" and not any(
            os.path.isfile(os.path.join(path, name)) for name in _TOKENIZER_FILES
        ):
            problems.append(
                f"tokenizer_path '{v}' has no tokenizer files "
                f"({'/'.join(_TOKENIZER_FILES)}). Point it at the model "
                f"directory or at a directory holding the tokenizer."
            )
    hf = str(hf_home or "").strip()
    if _is_local_path(hf) and not os.path.isdir(os.path.expanduser(hf)):
        problems.append(
            f"hf_home '{hf}' does not exist. The replay corpus is read from "
            f"there; aiperf falls back to downloading it from the Hub, which "
            f"fails on hosts without Hub access."
        )
    return problems


def resolve_corpus_offline(
    mode: str, *, ambient_offline: bool,
) -> bool:
    """Decide ``HF_DATASETS_OFFLINE`` for the aiperf subprocess.

    ``auto`` follows the ambient environment: images that declare themselves
    offline (``HF_HUB_OFFLINE=1``) have the corpus baked in, so the dataset
    loader is told to read the cache instead of probing the Hub — the probing
    costs ~85s per run in retries before it falls back to the same cache.
    ``always``/``never`` override for hosts whose cache state differs from
    what the image declares.
    """
    value = str(mode or "auto").strip().lower()
    if value == "always":
        return True
    if value == "never":
        return False
    return bool(ambient_offline)


def _aiperf_plugins_path(inferencex_path: Optional[str]) -> Optional[Path]:
    """Locate aiperf's plugin registry (the alias → HF repo id source of truth).

    Derived from the InferenceX checkout the benchmark already resolved
    (``inferencex_path`` points at ``utils/bench_serving/benchmark_serving.py``),
    same derivation as ``resolve_aiperf_cli``. None when it cannot be located —
    callers then skip registry-dependent checks instead of guessing.
    """
    if not inferencex_path:
        return None
    repo = Path(str(inferencex_path)).resolve().parents[2]
    candidate = (repo / "utils" / "aiperf" / "src" / "aiperf"
                 / "plugin" / "plugins.yaml")
    return candidate if candidate.is_file() else None


def dataset_hf_name(
    alias: str, inferencex_path: Optional[str] = None,
) -> Optional[str]:
    """HF repo id behind an aiperf ``--public-dataset`` alias, or None.

    Read from aiperf's own ``plugins.yaml`` (``metadata.hf_dataset_name``)
    rather than duplicated here — aliases are upstream's to define, and an
    unseen alias must stay unverified rather than assumed.
    """
    path = _aiperf_plugins_path(inferencex_path)
    if path is None:
        return None
    cached = _HF_NAME_CACHE.get(str(path))
    if cached is None:
        try:
            import yaml  # noqa: PLC0415 - only needed when the check runs
            loaded = yaml.safe_load(path.read_text()) or {}
            registry = loaded.get("public_dataset_loader") or {}
            cached = {
                name: (spec.get("metadata") or {}).get("hf_dataset_name")
                for name, spec in registry.items()
                if isinstance(spec, dict)
            }
        except Exception:  # noqa: BLE001 - an unreadable registry means "unknown"
            cached = {}
        _HF_NAME_CACHE[str(path)] = cached
    return cached.get(alias)


#: plugins.yaml alias → hf_dataset_name, keyed by registry path.
_HF_NAME_CACHE: Dict[str, Dict[str, Optional[str]]] = {}


def effective_hf_home(hf_home: Optional[str]) -> Path:
    """Where the corpus cache is looked up: config > $HF_HOME > datasets default."""
    explicit = str(hf_home or "").strip() or os.environ.get("HF_HOME", "").strip()
    return Path(os.path.expanduser(explicit)) if explicit else Path.home() / ".cache" / "huggingface"


def preflight_agentic_corpus(
    trace_dataset: str,
    *,
    hf_home: Optional[str],
    cache_offline: bool,
    inferencex_path: Optional[str] = None,
) -> List[str]:
    """Check the replay corpus is loadable the way this run will load it.

    Offline runs read the prepared cache and nothing else — a hub snapshot
    alone raises ``ConnectionError ... OfflineModeIsEnabled`` inside `datasets`,
    minutes into the run. Two ways to end up there, both silent today:

    - the host staged the snapshot but never built the cache (the image builds
      it at image-build time; bare metal needs ``agentic_corpus --with-cache``);
    - the resolved dataset is not the one that was baked (``trace_dataset: auto``
      picks the FULL corpus once the served context window reaches 256k, while
      images bake the 256k variant by default).

    Resolving the alias through aiperf's registry keeps this honest: an alias we
    cannot map is left unverified rather than guessed at.
    """
    if not cache_offline:
        return []
    repo = dataset_hf_name(str(trace_dataset), inferencex_path)
    if repo is None:
        return []
    root = effective_hf_home(hf_home)
    # Imported here: the registry package pulls dataset-stack modules that the
    # rest of this module keeps out of its import graph.
    from ..common.datasets import hf_cache  # noqa: PLC0415

    if hf_cache.cache_entries(root, repo):
        return []
    return [
        f"corpus '{trace_dataset}' ({repo}) has no prepared cache under "
        f"{root / 'datasets'} and this run is offline, so `datasets` cannot "
        f"load it. Images bake the cache at build time (bake_hf_dataset.sh); a "
        f"bare-metal staging dir needs `python -m ...agentic_corpus "
        f"--with-cache` run by the interpreter that will read it."
    ]


def build_agentic_command(
    params: Dict[str, Any],
    endpoint: Dict[str, str],
    tokenizer_path: str,
    aiperf_cli: str,
    artifact_dir: Path,
    concurrency: int,
    trace_dataset: str,
) -> List[str]:
    """Build the ``aiperf profile`` command for one concurrency point.

    Mirrors the InferenceX production replay command; see the module
    docstring for the flag provenance. ``endpoint`` carries api_url /
    api_key / model (InferenceBenchmarkBase.resolve_endpoint).
    """
    # aiperf wants the server root (--url) plus an explicit endpoint path;
    # acb's api_url conventionally ends in /v1.
    base_url = endpoint["api_url"].rstrip("/")
    if base_url.endswith("/v1"):
        base_url = base_url[: -len("/v1")]

    duration = int(params["duration_seconds"])

    cmd: List[str] = [
        aiperf_cli, "profile", "--scenario", "inferencex-agentx-mvp",
        "--url", base_url,
        "--endpoint", "/v1/chat/completions",
        "--endpoint-type", "chat",
        "--model", endpoint["model"],
        "--tokenizer", tokenizer_path,
        "--tokenizer-trust-remote-code",
    ]
    ep_key = endpoint.get("api_key")
    if ep_key and ep_key != "EMPTY":
        cmd += ["--api-key", ep_key]
    cmd += [
        "--streaming",
        "--concurrency", str(concurrency),
        "--benchmark-duration", str(duration),
        "--random-seed", _RANDOM_SEED,
        "--stats-interval", "30",
        "--trajectory-start-min-ratio", _TRAJECTORY_START_MIN_RATIO,
        "--trajectory-start-max-ratio", _TRAJECTORY_START_MAX_RATIO,
        "--warmup-requests-per-lane", str(params["warmup_requests_per_lane"]),
        "--warmup-grace-period", str(int(params.get("warmup_grace_period") or 1800)),
        "--trace-idle-gap-cap-seconds", _TRACE_IDLE_GAP_CAP,
        "--failed-request-threshold", str(params["failed_request_threshold"]),
        "--use-server-token-count",
        "--no-gpu-telemetry",
        "--num-dataset-entries", _NUM_DATASET_ENTRIES,
        "--slice-duration", _SLICE_DURATION,
        "--public-dataset", trace_dataset,
    ]
    max_ctx = params.get("max_context_length")
    if max_ctx:
        cmd += ["--max-context-length", str(int(max_ctx))]
    metrics_urls = params.get("server_metrics_urls")
    if metrics_urls:
        urls = [str(u) for u in (metrics_urls if isinstance(metrics_urls, (list, tuple)) else [metrics_urls])]
        if urls:
            cmd += ["--server-metrics", *urls]
    if duration < _SCENARIO_DURATION_FLOOR:
        # Opt in to the scenario's 900s floor break; aiperf flags the run
        # submission_valid:false (smoke tests only — config validation
        # requires allow_short_duration for this).
        cmd += ["--unsafe-override"]
    cmd += ["--output-artifact-dir", str(artifact_dir)]
    return cmd


# --------------------------------------------------------------------- #
# Artifact parsing                                                      #
# --------------------------------------------------------------------- #

#: (result field suffix, aiperf metric tag) for the latency families.
_LATENCY_TAGS = (
    ("ttft", "time_to_first_token"),
    ("itl", "inter_token_latency"),
    ("e2el", "request_latency"),
)

#: (result stat name, aiperf stat field) — aiperf uses avg/p50, not
#: mean/median.
_STAT_FIELDS = (("mean", "avg"), ("median", "p50"), ("p90", "p90"), ("p99", "p99"))


def _load_json(path: Path) -> Optional[Dict[str, Any]]:
    if not path.is_file():
        return None
    try:
        with path.open("r", encoding="utf-8") as f:
            data = json.load(f)
    except (json.JSONDecodeError, OSError):
        return None
    return data if isinstance(data, dict) else None


def _stat(profile: Dict[str, Any], tag: str, field: str) -> Optional[Any]:
    """Read one stat out of a metric block ``profile[tag][field]``."""
    block = profile.get(tag)
    if isinstance(block, dict):
        val = block.get(field)
        if isinstance(val, (int, float)) and not isinstance(val, bool):
            return val
    return None


def parse_agentic_artifacts(
    artifact_dir: Path,
    concurrency: int,
    params: Dict[str, Any],
) -> Optional[Dict[str, Any]]:
    """Parse one concurrency point's aiperf artifacts into a result group.

    Returns None when the engine aggregate JSON is missing/unparseable (the
    caller records the point as failed). Individual missing metrics are
    fine — they land as None and the report renders "—" (upstream contract:
    a missing field means "not applicable", not data loss).
    """
    profile = _load_json(Path(artifact_dir) / PROFILE_EXPORT_JSON)
    if profile is None:
        return None

    group: Dict[str, Any] = {
        "concurrency": concurrency,
        "duration_seconds": int(params["duration_seconds"]),
        "trace_dataset": resolve_trace_dataset(params),
    }

    # Throughput + request accounting (aggregate blocks carry avg only).
    # Request counts follow the REAL 754356e9 export schema, verified on an
    # A6000/vLLM smoke run: ``request_count`` is the profiling-phase request
    # total and ``error_summary`` is a list of {error_details, count} —
    # failed = sum of counts.
    for field, tag in (
        ("request_throughput", "request_throughput"),
        ("output_throughput", "output_token_throughput"),
        ("input_throughput", "input_token_throughput"),
        ("total_token_throughput", "total_token_throughput"),
        ("completed", "request_count"),
    ):
        val = _stat(profile, tag, "avg")
        group[field] = int(val) if field == "completed" and val is not None else val
    errors = profile.get("error_summary")
    if isinstance(errors, list):
        group["failed_requests"] = sum(
            int(e.get("count", 0) or 0)
            for e in errors if isinstance(e, dict)
        )
    else:
        group["failed_requests"] = None

    # Latency families: mean/median/p90/p99 per ttft/itl/e2el.
    for suffix, tag in _LATENCY_TAGS:
        for stat_name, field in _STAT_FIELDS:
            group[f"{stat_name}_{suffix}_ms"] = _stat(profile, tag, field)

    # TPOT has no dedicated tag; per-user output throughput (tokens/s/user)
    # is its reciprocal. None when the block is absent or zero (div-by-zero).
    # Percentile mapping inverts: TPOT p90 = 1000 / per-user p10.
    # median TPOT (1000/p50-per-user) is what the interactivity chart plots
    # (1000/median_tpot), so it is derived alongside the mean.
    for stat_name, field in (
        ("mean", "avg"), ("median", "p50"),
        ("p90", "p10"), ("p99", "p99"),
    ):
        v = _stat(profile, "output_token_throughput_per_user", field)
        group[f"{stat_name}_tpot_ms"] = (
            round(1000.0 / float(v), 3) if v else None)

    # Theoretical prefix-cache hit ceiling → fraction. The export carries
    # unit='%'; any other unit would make the /100 silently wrong by 100x, so
    # only a percent block is converted and the rest is passed through with a
    # warning (schema drift should be visible, not absorbed).
    block = profile.get("theoretical_prefix_cache_hit")
    theoretical = _stat(profile, "theoretical_prefix_cache_hit", "avg")
    unit = str(block.get("unit") or "").strip().lower() if isinstance(block, dict) else ""
    if theoretical is None:
        group["theoretical_cache_hit_rate"] = None
    elif unit in ("", "%", "percent"):
        group["theoretical_cache_hit_rate"] = round(float(theoretical) / 100.0, 4)
    else:
        logger.warning(
            "inference_perf(agentic): theoretical_prefix_cache_hit carries "
            "unit=%r (expected a percent) — passing the value through "
            "unconverted", unit,
        )
        group["theoretical_cache_hit_rate"] = round(float(theoretical), 4)

    # Scenario validity gates (submission_valid / coverage / reasons).
    # Keys are always present (None when absent) so downstream consumers
    # see a stable schema.
    group["submission_valid"] = None
    group["submission_invalid_reasons"] = None
    metadata = profile.get("metadata")
    if isinstance(metadata, dict):
        valid = metadata.get("submission_valid")
        if isinstance(valid, bool):
            group["submission_valid"] = valid
        reasons = metadata.get("submission_invalid_reasons")
        if reasons:
            group["submission_invalid_reasons"] = list(reasons)[:10]

    # A window that completed no request carries no measurement: throughput
    # and latency blocks are still exported (they describe the single
    # in-flight request), which reads as a real result. Flag it here so the
    # report shows 无效run instead of a number.
    if group.get("completed") == 0:
        reasons = list(group.get("submission_invalid_reasons") or [])
        if "no_completed_requests" not in reasons:
            reasons.append("no_completed_requests")
        group["submission_invalid_reasons"] = reasons
        group["submission_valid"] = False

    group.update(_parse_server_metrics(Path(artifact_dir) / SERVER_METRICS_EXPORT_JSON))
    return group


def _parse_server_metrics(path: Path) -> Dict[str, Any]:
    """Extract gpu_cache_hit_rate / kv_cache_usage_ratio from the server
    metrics export.

    Series are keyed by raw Prometheus names and differ per engine:
    - vLLM: hit rate = prefix_cache_hits.total / prefix_cache_queries.total
      (counters); KV usage = gpu_cache_usage_perc (gauge avg).
    - SGLang: cache_hit_rate (gauge avg); token_usage (gauge avg).
    Anything missing stays None (report shows "—").
    """
    out: Dict[str, Any] = {
        "gpu_cache_hit_rate": None,
        "cpu_cache_hit_rate": None,
        "kv_cache_usage_ratio": None,
    }
    data = _load_json(path)
    if data is None:
        return out
    metrics = data.get("metrics")
    if not isinstance(metrics, dict):
        return out

    def _first_stats(name: str) -> Optional[Dict[str, Any]]:
        block = metrics.get(name)
        if not isinstance(block, dict):
            return None
        series = block.get("series")
        if isinstance(series, list) and series and isinstance(series[0], dict):
            stats = series[0].get("stats")
            return stats if isinstance(stats, dict) else None
        return None

    # GPU prefix-cache hit rate.
    sglang_hit = _first_stats("sglang:cache_hit_rate")
    if sglang_hit and isinstance(sglang_hit.get("avg"), (int, float)):
        out["gpu_cache_hit_rate"] = round(float(sglang_hit["avg"]), 4)
    else:
        hits = _sum_counter_total(metrics, "vllm:prefix_cache_hits")
        queries = _sum_counter_total(metrics, "vllm:prefix_cache_queries")
        if hits is not None and queries:
            out["gpu_cache_hit_rate"] = round(hits / queries, 4)

    # KV cache usage ratio.
    for name in ("vllm:gpu_cache_usage_perc", "vllm:kv_cache_usage_perc", "sglang:token_usage"):
        stats = _first_stats(name)
        if stats and isinstance(stats.get("avg"), (int, float)):
            out["kv_cache_usage_ratio"] = round(float(stats["avg"]), 4)
            break

    # CPU/offload cache (optional; engine-dependent metric name).
    for name in ("vllm:cpu_cache_usage_perc", "vllm:external_kv_cache_usage_perc"):
        stats = _first_stats(name)
        if stats and isinstance(stats.get("avg"), (int, float)):
            out["cpu_cache_hit_rate"] = round(float(stats["avg"]), 4)
            break
    return out


def _sum_counter_total(metrics: Dict[str, Any], name: str) -> Optional[float]:
    """Sum ``total`` across all series of a counter metric."""
    block = metrics.get(name)
    if not isinstance(block, dict):
        return None
    series = block.get("series")
    if not isinstance(series, list):
        return None
    total = 0.0
    seen = False
    for entry in series:
        if not isinstance(entry, dict):
            continue
        stats = entry.get("stats")
        if isinstance(stats, dict) and isinstance(stats.get("total"), (int, float)):
            total += float(stats["total"])
            seen = True
    return total if seen else None
