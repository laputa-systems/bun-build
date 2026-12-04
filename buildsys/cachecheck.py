"""Compiler-cache equivalence: cache-off, cold kache and warm kache builds of one tree."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
from collections import Counter
from pathlib import Path

from buildsys import bunbuild
from buildsys.lockmodel import write_json_atomic

ARTIFACT_SUFFIXES = (".o", ".a", ".rlib")


class CacheCheckError(Exception):
    pass


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def artifact_digests(build_dir: Path) -> dict[str, str]:
    """Digest every compiled object, archive, Rust library and top-level executable."""
    digests: dict[str, str] = {}
    for directory, _, filenames in os.walk(build_dir):
        current = Path(directory)
        for filename in filenames:
            path = current / filename
            if path.is_symlink():
                continue
            top_level_executable = current == build_dir and os.access(path, os.X_OK)
            if filename.endswith(ARTIFACT_SUFFIXES) or top_level_executable:
                digests[path.relative_to(build_dir).as_posix()] = _sha256(path)
    return digests


def compare_artifacts(reference: dict[str, str], candidate: dict[str, str]) -> dict[str, list[str]]:
    return {
        "missing": sorted(reference.keys() - candidate.keys()),
        "unexpected": sorted(candidate.keys() - reference.keys()),
        "different": sorted(name for name in reference.keys() & candidate.keys() if reference[name] != candidate[name]),
    }


def event_language(event: dict[str, object]) -> str:
    return "cc" if "object_output" in event else "rust"


def summarize_events(events: list[dict[str, object]]) -> dict[str, object]:
    results: dict[str, Counter[str]] = {"cc": Counter(), "rust": Counter()}
    reasons: Counter[str] = Counter()
    for event in events:
        language = event_language(event)
        result = str(event.get("result"))
        results[language][result] += 1
        if result == "passthrough":
            reasons[f"{language}: {event.get('passthrough_reason')}"] += 1
    return {
        "results": {language: dict(sorted(counts.items())) for language, counts in results.items()},
        "passthrough_reasons": dict(reasons.most_common()),
    }


def read_events(runtime: Path, *, after: int) -> list[dict[str, object]]:
    log = runtime / "events.jsonl"
    if not log.is_file():
        return []
    events = []
    with log.open("rb") as stream:
        stream.seek(after)
        for line in stream:
            if line.strip():
                events.append(json.loads(line))
    return events


def _event_offset(runtime: Path) -> int:
    log = runtime / "events.jsonl"
    return log.stat().st_size if log.is_file() else 0


def _remove_owned_tree(path: Path, owner: Path) -> None:
    if path.is_symlink() or not path.resolve().is_relative_to(owner.resolve()):
        raise CacheCheckError(f"refusing to remove {path}: not a directory owned by {owner}")
    if path.exists():
        shutil.rmtree(path)


def require_warm_restores(summary: dict[str, object]) -> list[str]:
    results = summary["results"]
    assert isinstance(results, dict)
    failures = []
    for language in ("cc", "rust"):
        counts = results[language]
        assert isinstance(counts, dict)
        if counts.get("local_hit", 0) == 0:
            failures.append(f"warm build restored no {language} job")
        if counts.get("miss", 0) != 0:
            failures.append(f"warm build recompiled {counts['miss']} {language} jobs")
    return failures


def cache_equivalence(root: Path, triple: str, jobs: int) -> dict[str, object]:
    prepared = bunbuild.prepare_build(root, triple, bunbuild.CacheMode.KACHE)
    language = prepared["language"]
    assert isinstance(language, dict)
    source = language["source"]
    build_dir = prepared["build_dir"]
    kache = prepared["kache"]
    assert isinstance(source, Path) and isinstance(build_dir, Path) and isinstance(kache, Path)
    kache_env = bunbuild.kache_environment(root, triple, kache)
    store = Path(kache_env["KACHE_CACHE_DIR"])
    runtime = Path(kache_env["KACHE_RUNTIME_DIR"])

    _remove_owned_tree(build_dir, source)
    bunbuild.build(root, triple, jobs, bunbuild.CacheMode.OFF)
    reference = artifact_digests(build_dir)

    _remove_owned_tree(store, root / ".work")
    runs: dict[str, object] = {}
    failures: list[str] = []
    for name in ("cold", "warm"):
        _remove_owned_tree(build_dir, source)
        offset = _event_offset(runtime)
        bunbuild.build(root, triple, jobs, bunbuild.CacheMode.KACHE)
        summary = summarize_events(read_events(runtime, after=offset))
        comparison = compare_artifacts(reference, artifact_digests(build_dir))
        runs[name] = {"events": summary, "artifacts": comparison}
        failures.extend(f"{name}: {kind} {', '.join(names[:10])}" for kind, names in comparison.items() if names)
    warm = runs["warm"]
    assert isinstance(warm, dict)
    failures.extend(require_warm_restores(warm["events"]))
    report = {
        "schema_version": 1,
        "target": triple,
        "kache": str(kache),
        "reference_artifacts": len(reference),
        "runs": runs,
        "failures": failures,
    }
    write_json_atomic(root / ".work" / "cache-equivalence" / triple / "report.json", report)
    if failures:
        raise CacheCheckError("cache equivalence failed:\n" + "\n".join(failures))
    return report
