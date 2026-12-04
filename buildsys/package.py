from __future__ import annotations

import json
import os
import shutil
from pathlib import Path

from buildlib import hashing, release

from buildsys import bunbuild, product, releaseflow


class PackageError(Exception):
    pass


def stage_product(source: Path, build_dir: Path, stage: Path) -> Path:
    binary = build_dir / "bun"
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise PackageError(f"missing built Bun executable; build first: {binary}")
    license_file = source / "LICENSE.md"
    if not license_file.is_file():
        raise PackageError(f"pinned Bun source lacks LICENSE.md: {license_file}")
    install_root = stage / "tree"
    if stage.exists():
        if not stage.is_dir() or stage.is_symlink():
            raise PackageError(f"refusing to replace non-directory package stage: {stage}")
        shutil.rmtree(stage)
    install_bin = install_root / "bin"
    install_bin.mkdir(parents=True)
    shutil.copyfile(binary, install_bin / "bun")
    (install_bin / "bun").chmod(0o755)
    shutil.copyfile(license_file, install_root / "LICENSE.md")
    return install_root


def package(root: Path, triple: str) -> dict[str, object]:
    prepared = bunbuild.prepare_build(root, triple)
    language = prepared["language"]
    assert isinstance(language, dict)
    source = language["source"]
    build_dir = prepared["build_dir"]
    assert isinstance(source, Path) and isinstance(build_dir, Path)
    record_path = root / ".work" / "build-record" / f"{triple}.json"
    try:
        record = json.loads(record_path.read_text(encoding="utf-8"))
        provenance = releaseflow.provenance(root, triple)
    except (OSError, ValueError, releaseflow.ReleaseFlowError) as error:
        raise PackageError(f"cannot read successful build identity; build first: {error}") from error
    if not isinstance(record, dict):
        raise PackageError("invalid successful build identity; build first")
    for field in ("candidate_identity", "build_repository_revision"):
        if record.get(field) != provenance[field]:
            raise PackageError(f"built Bun does not match checkout {field}; rebuild first")
    if record.get("target") != triple:
        raise PackageError("built Bun target does not match; rebuild first")
    stage = root / ".work" / "package" / triple / "stage"
    install_root = stage_product(source, build_dir, stage)
    if record.get("sha256") != hashing.sha256_file(install_root / "bin" / "bun"):
        raise PackageError("built Bun executable does not match successful build; rebuild first")
    facts = product.upstream_facts(root)
    dist = root / "dist" / triple
    archive = dist / product.archive_name(facts["version"], triple)
    release.create_archive(install_root, archive, mtime=0, prefix=product.INSTALL_DIRNAME)
    archive_sha256 = hashing.sha256_file(archive)
    extra: dict[str, release.JSONInput] = {
        "archive": archive.name,
        "sha256": archive_sha256,
        "size": archive.stat().st_size,
    }
    extra.update(provenance)
    manifest = release.build_manifest(
        product=product.PRODUCT,
        version=facts["version"],
        target=triple,
        source_revision=facts["revision"],
        sources_lock_sha256=hashing.sha256_file(root / "sources.lock.json"),
        extra=extra,
    )
    manifest_path = release.write_manifest(dist, manifest)
    record = {
        "archive": str(archive),
        "manifest": str(manifest_path),
        "sha256": archive_sha256,
        "size": archive.stat().st_size,
        "version": facts["version"],
        "target": triple,
    }
    return record
