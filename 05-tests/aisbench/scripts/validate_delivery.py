#!/usr/bin/env python3
"""Validate an AI01 benchmark delivery batch."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path


CONFIG_RE = re.compile(r"^CFG-V\d{2}-T[1-5]-B-\d{2}$")
CONFIG_WRONG_RE = re.compile(r"^CFG-V\d{2}-T[1-5]-M[1-6]-\d{2}$")
RUN_RE = re.compile(
    r"^RUN-V\d{2}-T[1-5]-B(?:00|\d{2})-M[1-6]-"
    r"(?:1K|4K|8K|16K|32K|64K|128K|256K|MM01|MM02|NA)-"
    r"(?:PRE|A0|C1|S1|S2|AD|TR)-R\d{2}$"
)

REQUIRED_BATCH_FILES = [
    "run_index.csv",
    "run_index.json",
    "batch_index.csv",
    "batch_index.json",
    "KEY_METRICS.csv",
    "KEY_METRICS.json",
    "SUMMARY.md",
    "FILE_MAP.md",
    "CURVE_INDEX.md",
    "deviations.json",
]

REQUIRED_RUN_DIRS = [
    "result",
    "score",
    "log",
    "monitor",
    "evidence",
]

MODEL_NAMES = {
    "M1": "GLM-5.3",
    "M2": "Qwen3.8-27B",
    "M3": "GLM-5.3-Flash",
    "M4": "DeepSeek-V4.1-Flash",
    "M5": "Qwen3.8-Flash-Next",
    "M6": "Qwen3.5-27B",
}


def self_test() -> int:
    samples = {
        "CFG-V02-T4-B-05": True,
        "CFG-V02-T4-M5-01": False,
        "CFG-V02-T4-M3-03": False,
        "RUN-V02-T4-B01-M5-4K-AD-R01": True,
        "RUN-V02-T4-B01-M2-4K-AD-R01": True,
    }
    failures = []
    for value, expected in samples.items():
        if value.startswith("CFG-"):
            actual = bool(CONFIG_RE.fullmatch(value))
        else:
            actual = bool(RUN_RE.fullmatch(value))
        if actual != expected:
            failures.append(f"{value}: expected {expected}, got {actual}")
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print("self-test passed")
    return 0


def load_json(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None


def collect_config_ids(run_dir: Path) -> set[str]:
    values = set()
    for name in ("status.json",):
        path = run_dir / name
        if not path.is_file():
            continue
        data = load_json(path)
        if isinstance(data, dict) and data.get("config_id"):
            values.add(str(data["config_id"]))
    for path in (run_dir / "evidence").glob("*.json"):
        data = load_json(path)
        if isinstance(data, dict):
            value = data.get("config_id")
            if value:
                values.add(str(value))
    for path in (run_dir / "evidence").glob("*run_config.txt"):
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            key, sep, value = line.partition("=")
            if sep and key.strip() in ("config_id", "configuration_id"):
                values.update(
                    item.strip()
                    for item in re.split(r"[,;，；\s]+", value)
                    if item.strip().startswith("CFG-")
                )
    return values


def validate_config_ids(batch: Path, errors: list[str], warnings: list[str]):
    all_ids = set()
    for path in batch.rglob("*.json"):
        data = load_json(path)
        if not isinstance(data, (dict, list)):
            continue
        values = []
        if isinstance(data, dict):
            values = [data.get("config_id")]
        else:
            values = [
                item.get("config_id")
                for item in data
                if isinstance(item, dict)
            ]
        for value in values:
            if value:
                all_ids.update(
                    part.strip()
                    for part in re.split(r"[,;，；\s]+", str(value))
                    if part.strip().startswith("CFG-")
                )
    for config_id in sorted(all_ids):
        if CONFIG_RE.fullmatch(config_id):
            continue
        if CONFIG_WRONG_RE.fullmatch(config_id):
            errors.append(
                f"CONFIG_MODEL_CODE: {config_id}; use CFG-vendor-scene-B-NN"
            )
        else:
            warnings.append(f"CONFIG_PARTIAL_OR_EMBEDDED: {config_id}")


def validate_run(run_dir: Path, errors: list[str], warnings: list[str]):
    name = run_dir.name
    match = RUN_RE.fullmatch(name)
    if not match:
        errors.append(f"RUN_NAME_INVALID: {name}")
        return
    for subdir in REQUIRED_RUN_DIRS:
        if not (run_dir / subdir).is_dir():
            errors.append(f"MISSING_RUN_DIR: {name}/{subdir}")
    if not (run_dir / "SUMMARY.md").is_file():
        errors.append(f"MISSING_RUN_FILE: {name}/SUMMARY.md")
    if not (run_dir / "status.json").is_file():
        errors.append(f"MISSING_RUN_FILE: {name}/status.json")

    model_code = name.split("-")[5]
    if "Qwen3.8-Flash-Next" in name and model_code != "M5":
        errors.append(
            f"QWEN_FLASH_MODEL_CODE: {name}; Qwen3.8-Flash-Next uses M5"
        )

    config_ids = collect_config_ids(run_dir)
    if not config_ids:
        warnings.append(f"CONFIG_ID_NOT_FOUND: {name}")
    for config_id in sorted(config_ids):
        if CONFIG_RE.fullmatch(config_id):
            continue
        if CONFIG_WRONG_RE.fullmatch(config_id):
            errors.append(
                f"CONFIG_MODEL_CODE: {name} references {config_id}"
            )
        else:
            errors.append(f"CONFIG_ID_INVALID: {name} references {config_id}")

    stage = name.split("-")[-2]
    if stage == "A0":
        if not list((run_dir / "score").glob("*-SC.json")):
            warnings.append(f"A0_SCORE_JSON_MISSING: {name}")
        if not list((run_dir / "score").glob("*-SC.jsonl")):
            errors.append(f"A0_SCORE_JSONL_MISSING: {name}")
        cfg_files = list((run_dir / "evidence").glob("*cfg.py"))
        if not cfg_files:
            warnings.append(f"A0_CFG_MISSING: {name}")
        else:
            cfg_text = "\n".join(
                path.read_text(encoding="utf-8", errors="replace")
                for path in cfg_files
            )
            if "GPQA_Simple_Eval_postprocess" in cfg_text:
                errors.append(
                    f"WRONG_GSM8K_POSTPROCESS: {name} uses GPQA postprocessor"
                )
            if "gsm8k" not in cfg_text or "gsm8k_dataset" not in cfg_text:
                warnings.append(f"GSM8K_POSTPROCESS_NOT_CONFIRMED: {name}")

    if stage == "AD":
        pressure = run_dir / "result" / "pressure"
        raw = pressure / "ais_bench_out"
        if not raw.is_dir():
            errors.append(f"RAW_AISBENCH_DIR_MISSING: {name}/result/pressure/ais_bench_out")
        else:
            if not list(raw.rglob("m2_details.jsonl")):
                errors.append(f"RAW_DETAILS_MISSING: {name}")
            if not list(raw.rglob("m2.csv")):
                warnings.append(f"RAW_CSV_MISSING: {name}")
            if not list(raw.rglob("m2_plot.html")):
                warnings.append(f"RAW_PLOT_MISSING: {name}")
        new_derived = pressure / "pressure_after_5min"
        legacy_derived = pressure / "pressure_5min"
        derived = new_derived if new_derived.is_dir() else legacy_derived
        if not derived.is_dir():
            errors.append(f"DERIVED_WINDOW_MISSING: {name}")
        elif legacy_derived.is_dir() and not new_derived.is_dir():
            warnings.append(
                f"LEGACY_WINDOW_NAME: {name}/pressure_5min means after 300s, not a 5-minute slice"
            )
        metrics_candidates = list(derived.glob("*metrics*.json"))
        if metrics_candidates:
            metrics = load_json(metrics_candidates[0])
            if isinstance(metrics, dict):
                if float(metrics.get("window_start_s", -1)) != 300.0:
                    warnings.append(
                        f"WINDOW_START_NOT_300: {name} "
                        f"{metrics.get('window_start_s')}"
                    )
                duration = float(metrics.get("window_duration_s", 0))
                if duration and duration < 1200:
                    warnings.append(
                        f"WINDOW_SHORTER_THAN_20_MIN: {name} {duration}s"
                    )
                raw_count = metrics.get("source_curve_summary", {}).get(
                    "request_count"
                )
                derived_count = metrics.get("total")
                if (
                    isinstance(raw_count, int)
                    and isinstance(derived_count, int)
                    and raw_count < derived_count
                ):
                    errors.append(
                        f"DERIVED_EXCEEDS_RAW: {name} raw={raw_count} derived={derived_count}"
                    )
        else:
            warnings.append(f"DERIVED_METRICS_MISSING: {name}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("batch_dir", nargs="?")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if not args.batch_dir:
        parser.error("batch_dir is required unless --self-test is used")

    batch = Path(args.batch_dir).resolve()
    errors = []
    warnings = []
    if not batch.is_dir():
        errors.append(f"BATCH_DIR_MISSING: {batch}")
    else:
        for name in REQUIRED_BATCH_FILES:
            if not (batch / name).is_file():
                errors.append(f"MISSING_BATCH_FILE: {name}")
        run_dirs = sorted(
            path for path in batch.iterdir()
            if path.is_dir() and path.name.startswith("RUN-")
        )
        if not run_dirs:
            errors.append("NO_RUN_DIRECTORIES")
        for run_dir in run_dirs:
            validate_run(run_dir, errors, warnings)
        validate_config_ids(batch, errors, warnings)

    result = {
        "batch_dir": str(batch),
        "status": "PASS" if not errors else "FAIL",
        "error_count": len(errors),
        "warning_count": len(warnings),
        "errors": errors,
        "warnings": warnings,
    }
    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        print(f"status: {result['status']}")
        print(f"errors: {len(errors)}")
        for error in errors:
            print(f"ERROR: {error}")
        print(f"warnings: {len(warnings)}")
        for warning in warnings:
            print(f"WARN: {warning}")
    return 0 if not errors else 1


if __name__ == "__main__":
    raise SystemExit(main())
