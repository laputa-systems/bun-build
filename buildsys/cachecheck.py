"""Compiler-cache equivalence: cache-off, cold kache and warm kache builds of one tree."""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from collections import Counter
from collections.abc import Callable
from pathlib import Path

from buildlib import release

from buildsys import bunbuild, package, product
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


def package_digest(root: Path, source: Path, build_dir: Path) -> str:
    scratch = root / ".work" / "cache-equivalence"
    scratch.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch) as temporary:
        work = Path(temporary)
        try:
            tree = package.stage_product(source, build_dir, work / "stage")
        except package.PackageError as error:
            raise CacheCheckError(f"cannot stage cache comparison package: {error}") from error
        archive = release.create_archive(tree, work / "bun.tar.xz", mtime=0, prefix=product.INSTALL_DIRNAME)
        return _sha256(archive)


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
    reference_package = package_digest(root, source, build_dir)

    _remove_owned_tree(store, root / ".work")
    runs: dict[str, object] = {}
    failures: list[str] = []
    for name in ("cold", "warm"):
        _remove_owned_tree(build_dir, source)
        offset = _event_offset(runtime)
        bunbuild.build(root, triple, jobs, bunbuild.CacheMode.KACHE)
        summary = summarize_events(read_events(runtime, after=offset))
        comparison = compare_artifacts(reference, artifact_digests(build_dir))
        archive = package_digest(root, source, build_dir)
        package_matches = archive == reference_package
        runs[name] = {"events": summary, "artifacts": comparison, "package_sha256": archive, "package_matches": package_matches}
        failures.extend(f"{name}: {kind} {', '.join(names[:10])}" for kind, names in comparison.items() if names)
        if not package_matches:
            failures.append(f"{name}: package archive differs")
    warm = runs["warm"]
    assert isinstance(warm, dict)
    failures.extend(require_warm_restores(warm["events"]))
    mutations = mutation_checks(root, triple, prepared) if not failures else {}
    report = {
        "mutations": mutations,
        "schema_version": 1,
        "target": triple,
        "kache": str(kache),
        "reference_artifacts": len(reference),
        "reference_package_sha256": reference_package,
        "runs": runs,
        "failures": failures,
    }
    write_json_atomic(root / ".work" / "cache-equivalence" / triple / "report.json", report)
    if failures:
        raise CacheCheckError("cache equivalence failed:\n" + "\n".join(failures))
    return report


def mutation_checks(root: Path, triple: str, prepared: dict[str, object]) -> dict[str, object]:
    llvm_bin = prepared["llvm_bin"]
    language = prepared["language"]
    kache = prepared["kache"]
    assert isinstance(llvm_bin, Path) and isinstance(language, dict) and isinstance(kache, Path)
    rust = language["rust"]
    assert isinstance(rust, Path)
    work = root / ".work" / "cache-mutations" / triple
    _remove_owned_tree(work, root / ".work")
    work.mkdir(parents=True)
    env = bunbuild.build_environment(prepared, triple, root)
    env["KACHE_CACHE_DIR"] = str(work / "store")
    runtime = Path(env["KACHE_RUNTIME_DIR"])
    clang = llvm_bin / "clang++"
    rustc = rust / "bin" / "rustc"
    ar = llvm_bin / "llvm-ar"
    results: dict[str, object] = {}

    def run(command: list[str], *, wrapped: bool = False) -> None:
        argv = [str(kache), *command] if wrapped else command
        result = subprocess.run(argv, cwd=work, env=env, text=True, capture_output=True, check=False)
        if result.returncode:
            raise CacheCheckError(f"mutation command failed ({result.returncode}): {argv}\n{result.stdout}{result.stderr}")

    def check(name: str, command: list[str], output: Path, mutate: Callable[[], object]) -> None:
        run(command)
        baseline = output.read_bytes()
        output.unlink()
        offset = _event_offset(runtime)
        run(command, wrapped=True)
        original = output.read_bytes()
        output.unlink()
        run(command, wrapped=True)
        restored = output.read_bytes()
        mutate()
        output.unlink()
        run(command)
        expected = output.read_bytes()
        output.unlink()
        run(command, wrapped=True)
        actual = output.read_bytes()
        events = read_events(runtime, after=offset)
        observed = [event.get("result") for event in events]
        if observed != ["miss", "local_hit", "miss"]:
            raise CacheCheckError(f"{name}: expected miss, local_hit, miss; got {observed}: {events}")
        if original != baseline or original != restored or expected != actual or original == expected:
            raise CacheCheckError(f"{name}: baseline=original {baseline == original}, original=restored {original == restored}, expected=actual {expected == actual}, original=expected {original == expected}")
        results[name] = {"events": observed, "bytes_match": True}

    (work / "header.h").write_text("#pragma once\ninline int value() { return 1; }\n")
    (work / "use.cc").write_text("int result() { return value(); }\n")
    cxx = [str(clang), "-MMD", "-MT", "use.o", "-MF", "use.o.d", "-c", "use.cc", "-o", "use.o"]

    def header(value: int) -> None:
        (work / "header.h").write_text(f"#pragma once\ninline int value() {{ return {value}; }}\n")

    def pch() -> None:
        run([str(clang), "-x", "c++-header", "header.h", "-o", "header.pch"])

    try:
        run([str(kache), "daemon", "start"])
        generated = [str(clang), "-include", "header.h", *cxx[1:]]
        check("generated_header", generated, work / "use.o", lambda: header(2))
        header(1)
        pch()
        pch_command = [str(clang), "-Winvalid-pch", "-Xclang", "-include-pch", "-Xclang", "header.pch", "-Xclang", "-include", "-Xclang", "header.h", *cxx[1:]]

        def change_pch() -> None:
            header(3)
            pch()

        check("pch", pch_command, work / "use.o", change_pch)
        (work / "generated.rs").write_text("pub fn value() -> i32 { 1 }\n")
        (work / "lib.rs").write_text('include!(concat!(env!("OUT_DIR"), "/generated.rs"));\n')
        env["OUT_DIR"] = str(work)
        rust_command = [str(rustc), "--crate-name", "fixture", "--crate-type", "rlib", "--emit=dep-info,link", "--out-dir", ".", f"--remap-path-prefix={work}={'/proc/self/cwd' if triple.endswith('linux-musl') else '/kache/workspace'}", "lib.rs"]
        check("rust_generated", rust_command, work / "libfixture.rlib", lambda: (work / "generated.rs").write_text("pub fn value() -> i32 { 2 }\n"))
        (work / "native.c").write_text("int native_value(void) { return 1; }\n")
        (work / "lib.rs").write_text('extern "C" { fn native_value() -> i32; }\npub fn value() -> i32 { unsafe { native_value() } }\n')

        def native(value: int) -> None:
            (work / "native.c").write_text(f"int native_value(void) {{ return {value}; }}\n")
            run([str(clang), "-c", "native.c", "-o", "native.o"])
            run([str(ar), "rcs", "libnative.a", "native.o"])

        native(1)
        native_command = [*rust_command, "-L", "native=.", "-l", "static=native"]
        check("rust_native", native_command, work / "libfixture.rlib", lambda: native(2))
    finally:
        stopped = subprocess.run([str(kache), "daemon", "stop"], cwd=work, env=env, text=True, capture_output=True, check=False)
        if stopped.returncode:
            message = f"failed to stop mutation cache daemon: {stopped.stderr}"
            if sys.exception() is None:
                raise CacheCheckError(message)
            print(message, file=sys.stderr)
    return results
