# Copyright (c) 2026 AIClusterBench Team
# SPDX-License-Identifier: MIT

"""Prepare and verify the HF dataset caches baked into images.

Contract (docs/proposals/image-baked-datasets.md):

- **producer consistency** — a derived cache is built by the toolchain that
  will read it, at image build time. A cache built elsewhere (a staging host
  with another ``datasets`` version) is not a valid input: the arrow files and
  the ``dataset_info.json`` feature types are version-specific, and a mismatch
  only shows up as a runtime failure deep into a benchmark run.
- **build-time offline check** — every baked dataset asset is loaded once,
  offline, through the same call the runtime makes.

Why a cache at all: ``datasets`` resolves a repo id by attempting the Hub and
then looking for its own prepared cache (``CachedDatasetModuleFactory``, keyed
by the sanitized repo id). With only a hub snapshot present, an offline run
fails with ``OfflineModeIsEnabled`` — the snapshot alone is not loadable by
repo id. This module builds that prepared entry from the snapshot that is
already on disk, so no network is involved.

Why the intermediate directory: the builder derives the dataset name (and thus
the arrow shard names) from the loaded path's basename, while the cache lookup
derives it from the cache key. Loading through ``<tmp>/<dataset-name>`` makes
both agree, so relocating the built tree to the sanitized repo id keeps the
shard names valid.

Run standalone (this is how the image build and CI call it)::

    python3 .../hf_cache.py bake   --hf-home /workspace/datasets/hf-cache \
                                   --repo semianalysisai/cc-traces-weka-062126-256k
    python3 .../hf_cache.py verify --hf-home /workspace/datasets/hf-cache \
                                   --repo semianalysisai/cc-traces-weka-062126-256k \
                                   --expect-rows 393
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import shutil
import sys
from pathlib import Path
from typing import Any, Callable, List, Optional, Sequence

#: Hub cache layout huggingface_hub writes under ``HF_HOME``.
HUB_DIR = "hub"
#: ``datasets`` prepared-cache root under ``HF_HOME``.
CACHE_DIR = "datasets"
#: Scratch dir for the builder's intermediate layout (inside HF_HOME).
BAKE_DIR = ".bake"


def sanitized(repo: str) -> str:
    """Cache-key form of a repo id (``org/name`` → ``org___name``)."""
    return repo.replace("/", "___")


def cache_root(hf_home: Path) -> Path:
    return Path(hf_home) / CACHE_DIR


def snapshot_path(hf_home: Path, repo: str) -> Optional[Path]:
    """The staged hub snapshot for *repo*, or None when it is not present."""
    root = Path(hf_home) / HUB_DIR / f"datasets--{repo.replace('/', '--')}"
    snaps = sorted(p for p in root.glob("snapshots/*/") if p.is_dir())
    return snaps[-1] if snaps else None


def cache_entries(hf_home: Path, repo: str) -> List[Path]:
    """Prepared-cache entries for *repo* (``<config>/<version>/<hash>``)."""
    root = cache_root(hf_home) / sanitized(repo)
    return sorted(p for p in root.glob("*/*/*") if (p / "dataset_info.json").is_file())


def _datasets_load(path_or_repo: str, split: str, cache_dir: Optional[str]) -> Any:
    """Default loader: the call aiperf makes, plus an explicit cache_dir."""
    from datasets import load_dataset  # lazy: only the bake/verify host needs it

    kwargs = {"split": split}
    if cache_dir:
        kwargs["cache_dir"] = cache_dir
    return load_dataset(path_or_repo, **kwargs)


def _dataset_rows(loaded: Any) -> int:
    """Row count of whatever the loader returned (Dataset or DatasetDict)."""
    if hasattr(loaded, "__len__"):
        return len(loaded)
    return len(loaded["train"])


def bake_cache(
    hf_home: Path,
    repo: str,
    *,
    split: str = "train",
    loader: Optional[Callable[[str, str, Optional[str]], Any]] = None,
    verifier: Optional[Callable[[str], int]] = None,
    expect_rows: Optional[int] = None,
) -> Path:
    """Build the prepared cache for *repo* from the local snapshot.

    Always rebuilds. Reusing a cache because it *loads* is not enough: a newer
    ``datasets`` reads an older cache happily while deserialising its nested
    JSON differently (the corpus came back with the request and sub-request
    fields flattened together, which the consumer's strict model rejects). Only
    a build by the reading library guarantees the shape it expects, so any
    existing entry is discarded first.
    """
    hf_home = Path(hf_home)
    loader = loader or _datasets_load
    verify = verifier or (
        lambda repo_id: verify_cache(hf_home, repo_id, expect_rows=expect_rows)
    )

    existing = cache_root(hf_home) / sanitized(repo)
    if cache_entries(hf_home, repo):
        print(f"[hf_cache] {repo}: replacing the existing cache at {existing}")
        shutil.rmtree(existing, ignore_errors=True)

    snapshot = snapshot_path(hf_home, repo)
    if snapshot is None:
        raise RuntimeError(
            f"No hub snapshot for {repo} under {hf_home / HUB_DIR}. "
            f"Stage it first (agentic_corpus / hf download); the prepared cache "
            f"cannot be built from nothing."
        )

    # Load through a directory whose basename IS the dataset name so the arrow
    # shards and the cache key agree (see module docstring).
    scratch = hf_home / BAKE_DIR
    scratch.mkdir(parents=True, exist_ok=True)
    link = scratch / repo.split("/")[-1]
    if link.is_symlink() or link.exists():
        link.unlink() if link.is_symlink() else shutil.rmtree(link, ignore_errors=True)
    link.symlink_to(snapshot)

    try:
        loader(str(link), split, str(cache_root(hf_home)))
    finally:
        link.unlink(missing_ok=True)
        try:                       # leave no empty scratch dir in the image
            scratch.rmdir()
        except OSError:
            pass

    built = cache_root(hf_home) / repo.split("/")[-1]
    target = cache_root(hf_home) / sanitized(repo)
    if not built.is_dir():
        raise RuntimeError(
            f"Building the cache for {repo} produced no {built} — the loader "
            f"did not write under {cache_root(hf_home)}."
        )
    shutil.rmtree(target, ignore_errors=True)
    shutil.move(str(built), str(target))
    print(f"[hf_cache] {repo}: cache built from {snapshot} → {target}")

    rows = verify(repo)
    print(f"[hf_cache] {repo}: verified offline ({rows} rows)")
    return target


@contextlib.contextmanager
def _offline_environment(hf_home: Path):
    """Set the hub/datasets offline switches for the duration of the block.

    ``datasets`` reads them at import time, so a verification has to run under
    the same conditions the image build will. They are restored on exit: leaving
    process-wide ``HF_*`` switches behind changes how later callers — and later
    tests — see the host, which is how an ambient-offline assertion could fail
    only when the suite ran in one order.
    """
    keys = ("HF_HOME", "HF_HUB_OFFLINE", "HF_DATASETS_OFFLINE")
    saved = {k: os.environ.get(k) for k in keys}
    os.environ["HF_HOME"] = str(hf_home)
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_DATASETS_OFFLINE"] = "1"
    try:
        yield
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def verify_cache(
    hf_home: Path,
    repo: str,
    *,
    split: str = "train",
    expect_rows: Optional[int] = None,
    loader: Optional[Callable[[str, str, Optional[str]], Any]] = None,
) -> int:
    """Load *repo* the way a run does (offline, by repo id) and return its rows.

    The offline switches are set before ``datasets`` is imported: the runtime
    image exports ``HF_HUB_OFFLINE=1``, and ``datasets`` reads
    ``HF_DATASETS_OFFLINE`` for the corpus. Verifying under those same
    conditions is the point — it is what turns a broken bake into a failed
    build instead of a failed benchmark.

    For the same reason this sets the offline switches in ``os.environ`` and
    imports the dataset stack: it is an image-build / CLI entry point, not
    something to call from inside a running benchmark process (runtime checks
    use the pure helpers, ``cache_entries``). The switches are restored on
    exit, so a verification never leaves the host looking offline.
    """
    loader = loader or _datasets_load

    try:
        with _offline_environment(hf_home):
            loaded = loader(repo, split, None)
    except Exception as exc:  # noqa: BLE001
        raise RuntimeError(
            f"{repo} does not load offline from {hf_home}. "
            f"The hub snapshot and/or the prepared cache under "
            f"{cache_root(hf_home) / sanitized(repo)} is missing or was built "
            f"by a different `datasets` version. Rebuild the image (the cache is "
            f"generated at build time). Cause: {type(exc).__name__}: {exc}"
        ) from exc

    rows = _dataset_rows(loaded)
    if expect_rows is not None and rows != expect_rows:
        raise RuntimeError(
            f"{repo} loaded {rows} rows, expected {expect_rows}."
        )
    return rows


def bake_and_verify(
    hf_home: Path,
    repos: Sequence[str],
    *,
    split: str = "train",
    expect_rows: Optional[int] = None,
) -> None:
    """Bake then verify every repo; raises on the first failure."""
    for repo in repos:
        bake_cache(hf_home, repo, split=split, expect_rows=expect_rows)


def _pack_payload_dirs(pack_dir: Path, fmt: Optional[str]) -> List[Path]:
    """The ``save_to_disk`` tree(s) inside a pack, for both documented layouts.

    ``pack_manager`` writes either a plain ``data/`` tree
    (``datasets_save_to_disk``) or an EvalScope-style ``data/datasets/<name>-<hash>/``
    layout with one tree per stored split (``evalscope_dataset_dir``, e.g. a
    test split plus a few-shot train split). The gate has to read the same
    trees the runtime will, whichever form the pack uses.
    """
    payload = Path(pack_dir) / "data"
    nested = payload / "datasets"
    if fmt == "evalscope_dataset_dir" or nested.is_dir():
        return sorted(p for p in nested.iterdir() if (p / "dataset_info.json").is_file())
    # Flat layout: hand the whole data/ dir to the loader, exactly as the
    # runtime does — it decides what is loadable.
    return [payload] if payload.is_dir() else []


def verify_packs(
    datasets_root: Path,
    *,
    loader: Optional[Callable[[str], Any]] = None,
    expect_any: bool = False,
) -> dict:
    """Load every baked Benchmark Pack with the image's own ``datasets``.

    Packs are ``save_to_disk`` products: they carry the same version contract
    as the corpus cache (an arrow payload plus a feature schema read by
    whatever ``datasets`` is installed), so they get the same build-time gate.
    Returns ``{pack_name: rows}``; an unpacked directory without ``pack.json``
    is skipped (the tarball next to it is what a consumer unpacks).

    ``expect_any`` turns "found none" into a failure. The pack content is
    gitignored staging, so a build from a checkout that never populated it
    bakes an empty ``/workspace/datasets`` and the accuracy benchmarks fail at
    run time with "Benchmark Pack 'gsm8k' was not found" — a build-time check
    is the only place that is cheap to notice.
    """
    root = Path(datasets_root)
    loader = loader or (lambda path: __import__("datasets").load_from_disk(path))

    verified: dict = {}
    for manifest in sorted(root.glob("*/pack.json")):
        name = manifest.parent.name
        try:
            fmt = json.loads(manifest.read_text()).get("format")
        except Exception:  # noqa: BLE001 - fall back to layout sniffing
            fmt = None
        payloads = _pack_payload_dirs(manifest.parent, fmt)
        if not payloads:
            raise RuntimeError(
                f"Pack '{name}' has {manifest} but no loadable data tree under "
                f"{manifest.parent / 'data'} (neither a save_to_disk dir nor an "
                f"EvalScope dataset dir). Rebuild the pack."
            )
        rows = 0
        for payload in payloads:
            try:
                rows += _dataset_rows(loader(str(payload)))
            except Exception as exc:  # noqa: BLE001
                raise RuntimeError(
                    f"Pack '{name}' does not load with this image's `datasets` "
                    f"({type(exc).__name__}: {exc}) at {payload}. The pack is a "
                    f"derived artifact — regenerate it in the environment that "
                    f"reads it, then rebuild the image."
                ) from exc
        verified[name] = rows
        suffix = f" ({len(payloads)} trees)" if len(payloads) > 1 else ""
        print(f"[hf_cache] pack {name}: {rows} rows (offline){suffix}")
    if not verified:
        if expect_any:
            raise RuntimeError(
                f"No Benchmark Packs under {root}, but this image is built to "
                f"include them. The pack content lives in "
                f"vendors/common/datasets/infer-packs/ (staged locally, not in "
                f"git) — populate it with pack_manager before building, or "
                f"build with INCLUDE_DATASETS=false to ship an image that "
                f"expects the datasets to be mounted at run time."
            )
        print(f"[hf_cache] no packs under {root} (nothing to verify)")
    return verified


# --------------------------------------------------------------------------- #
# CLI (called by vendors/common/docker/scripts/bake_hf_dataset.sh)             #
# --------------------------------------------------------------------------- #

def _parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Bake/verify HF dataset caches baked into acb images.",
    )
    parser.add_argument("action", choices=["bake", "verify", "inspect", "verify-packs"])
    parser.add_argument("--hf-home", default=os.environ.get("HF_HOME"),
                        help="HF_HOME of the image (default: $HF_HOME).")
    parser.add_argument("--repo", action="append", default=None,
                        help="Dataset repo id; repeatable.")
    parser.add_argument("--datasets-root", default="/workspace/datasets",
                        help="Root holding baked packs (verify-packs).")
    parser.add_argument("--expect-packs", action="store_true",
                        help="Fail when no pack is found (verify-packs): the "
                             "image is supposed to ship them.")
    parser.add_argument("--split", default="train")
    parser.add_argument("--expect-rows", type=int, default=None,
                        help="Assert the row count (bake and verify).")
    args = parser.parse_args(argv)
    if args.action != "verify-packs":
        if not args.hf_home:
            parser.error("--hf-home (or $HF_HOME) is required.")
        if not args.repo:
            parser.error("--repo is required.")
    return args


def main(argv: Optional[Sequence[str]] = None) -> int:  # pragma: no cover - CLI
    args = _parse_args(argv)
    hf_home = Path(args.hf_home) if args.hf_home else None
    if args.action == "inspect":
        for repo in args.repo:
            snap = snapshot_path(hf_home, repo)
            entries = cache_entries(hf_home, repo)
            print(json.dumps({
                "repo": repo,
                "snapshot": str(snap) if snap else None,
                "cache_entries": [str(e) for e in entries],
            }, indent=2))
        return 0
    if args.action == "verify-packs":
        verify_packs(Path(args.datasets_root), expect_any=args.expect_packs)
        return 0
    for repo in args.repo:
        if args.action == "bake":
            bake_cache(hf_home, repo, split=args.split,
                       expect_rows=args.expect_rows)
        else:
            rows = verify_cache(hf_home, repo, split=args.split,
                                expect_rows=args.expect_rows)
            print(f"[hf_cache] {repo}: {rows} rows (offline)")
    return 0


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())