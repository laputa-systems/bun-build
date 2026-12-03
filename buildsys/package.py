from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
from pathlib import Path

from buildlib import hashing, release

from buildsys import bunbuild, product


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


def repository_revision(root: Path) -> str | None:
    result = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, text=True, capture_output=True, check=False)
    if result.returncode != 0:
        return None
    revision = result.stdout.strip()
    return revision if len(revision) == 40 else None


def package(root: Path, triple: str) -> dict[str, object]:
    prepared = bunbuild.prepare_build(root, triple)
    language = prepared["language"]
    assert isinstance(language, dict)
    source = language["source"]
    build_dir = prepared["build_dir"]
    assert isinstance(source, Path) and isinstance(build_dir, Path)
    stage = root / ".work" / "package" / triple / "stage"
    install_root = stage_product(source, build_dir, stage)
    facts = product.upstream_facts(root)
    dist = root / "dist" / triple
    archive = dist / product.archive_name(facts["version"], triple)
    release.create_archive(install_root, archive, mtime=0, prefix=product.INSTALL_DIRNAME)
    archive_sha256 = hashing.sha256_file(archive)
    patch = root / "patches" / "bun" / "controlled-ninja.patch"
    extra: dict[str, release.JSONInput] = {
        "archive": archive.name,
        "sha256": archive_sha256,
        "size": archive.stat().st_size,
        "upstream_revision": facts["revision"],
        "webkit_revision": facts["webkit_revision"],
        "controlled_patch_sha256": hashlib.sha256(patch.read_bytes()).hexdigest(),
        "toolchain": {
            "gluon": str(prepared["gluon_bin"]),
            "llvm": str(prepared["llvm_bin"]),
        },
    }
    build_revision = repository_revision(root)
    if build_revision is not None:
        extra["build_repository_revision"] = build_revision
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
